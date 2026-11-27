-- HD63450 DMA controller, four channels on one datapath.
--
-- Upstream's DMA63450 (Puu-san, GPL-3.0) gave each channel a whole dma1ch: its own address and count
-- registers with their adders and its own bus sequencer, though the arbiter lets one channel on the bus at a
-- time. Here each channel keeps only what runs while it waits (dma63450_ch: mode registers, status, the
-- errors, idle and request waiting), and one engine does the bus work and the arithmetic for the channel the
-- arbiter picked (actch), on a store holding every channel's MAR, DAR, BAR, MTC and BTC, which is read and
-- written at one row: actch's while a channel has the bus, the addressed channel's while the CPU has it.
-- The behaviour, the ports and the timing are upstream's, cycle for cycle (sim/dmac checks it against
-- upstream's dma1ch in lockstep); a channel's bus registers left over from its last transfer (b_addr,
-- b_dout) are the engine's, so they show the last channel's while no strobe is out.
LIBRARY	IEEE;
USE	IEEE.STD_LOGIC_1164.ALL;
USE	IEEE.STD_LOGIC_UNSIGNED.ALL;
USE	work.dma63450_pkg.all;

entity DMA63450 is
generic(
	BASEADDR	:std_logic_vector(23 downto 8)	:=x"e840";
	HAS_CH1		:boolean	:=false		--channel 1 serves SASI alone
);
port(
	addrin	:in std_logic_vector(23 downto 0);
	m_as	:in std_logic;
	b_rd	:in std_logic;
	b_wr	:in std_logic_vector(1 downto 0);
	b_addr	:out std_logic_vector(23 downto 0);
	b_as	:out std_logic;
	b_rwn	:out std_logic;
	b_uds	:out std_logic;
	b_lds	:out std_logic;
	b_dout	:out std_logic_vector(15 downto 0);
	b_doe	:out std_logic;
	b_din	:in std_logic_vector(15 downto 0);
	b_ack	:in std_logic;
	b_conte	:out std_logic;

	drq0		:in std_logic;
	dack0		:out std_logic;
	pcli0		:in std_logic;
	pclo0		:out std_logic;
	doneo0		:out std_logic;

	drq1		:in std_logic;
	dack1		:out std_logic;
	pcli1		:in std_logic;
	pclo1		:out std_logic;
	doneo1		:out std_logic;

	drq2		:in std_logic;
	dack2		:out std_logic;
	pcli2		:in std_logic;
	pclo2		:out std_logic;
	doneo2		:out std_logic;

	drq3		:in std_logic;
	dack3		:out std_logic;
	pcli3		:in std_logic;
	pclo3		:out std_logic;
	doneo3		:out std_logic;

	d_rd		:out std_logic;
	d_wr		:out std_logic;

	donei		:in std_logic;

	dtc			:out std_logic;

	int			:out std_logic;
	ivect		:out std_logic_vector(7 downto 0);
	iack		:in std_logic;

	clk			:in std_logic;
	ce          :in std_logic := '1';
	is_ch3      :in std_logic;
	scsi_mode	:in std_logic := '0';
	rstn		:in std_logic;

	ch3_sabevt	:out std_logic := '0';

	-- a save state's port, while the machine is frozen: a chain through the channels and the arbiter
	-- (ss_clen bits, ss_si in, ss_so out; the numbers and the states through images taken by ss_cap and
	-- put back by ss_com), and the store of the address and count registers a word at a time (ss_pa:
	-- the channel, then MAR high and low, DAR, BAR, MTC, BTC)
	ss_sh		:in std_logic := '0';
	ss_cap		:in std_logic := '0';
	ss_com		:in std_logic := '0';
	ss_si		:in std_logic := '0';
	ss_so		:out std_logic;
	ss_clen		:out std_logic_vector(10 downto 0);
	ss_pen		:in std_logic := '0';
	ss_pa		:in std_logic_vector(4 downto 0) := (others=>'0');
	ss_pwr		:in std_logic := '0';
	ss_pd		:in std_logic_vector(15 downto 0) := (others=>'0');
	ss_pq		:out std_logic_vector(15 downto 0)
);

end DMA63450;

architecture rtl of DMA63450 is
signal	rd		:std_logic;
signal	wr		:std_logic_vector(1 downto 0);
signal	regrdv	:std_logic_vector(3 downto 0);
signal	regwhv	:std_logic_vector(3 downto 0);
signal	regwlv	:std_logic_vector(3 downto 0);
signal	irqv	:std_logic_vector(3 downto 0);
signal	busreqv	:std_logic_vector(4 downto 0);
signal	busactv	:std_logic_vector(3 downto 0);
signal	reqgv:std_logic_vector(3 downto 0);
signal	buschkv	:std_logic_vector(4 downto 0);
signal	pri0,pri1,pri2,pri3		:std_logic_vector(3 downto 0);
signal	actch	:integer range 0 to 4;
signal	lm_as	:std_logic;
signal	gc_bt	:std_logic_vector(1 downto 0);
signal	gc_br	:std_logic_vector(1 downto 0);
signal	bwcount	:integer range 0 to (128*16)-1;
signal	brcount	:integer range 0 to 129;
signal	blen		:integer range 0 to 128;
signal	bwtotal	:integer range 0 to (128*16)-1;
signal	lrar_allow	:std_logic;
signal	bren	:std_logic;

type slv16_a is array(0 to 3) of std_logic_vector(15 downto 0);
type slv8_a is array(0 to 3) of std_logic_vector(7 downto 0);
type slv2_a is array(0 to 3) of std_logic_vector(1 downto 0);
type st_a is array(0 to 3) of dma_state_t;
type int3_a is array(0 to 3) of integer range 0 to 3;

signal	regrdat_v	:slv16_a;
signal	regw_v		:slv2_a;
signal	ivect_v		:slv8_a;
signal	prot_v		:std_logic_vector(3 downto 0);
signal	donev		:std_logic_vector(3 downto 0);
signal	pclov		:std_logic_vector(3 downto 0);
signal	ch_state	:st_a;
signal	ch_reqwait	:std_logic_vector(3 downto 0);
signal	ch_err		:std_logic_vector(3 downto 0);
signal	ch_act		:std_logic_vector(3 downto 0);
signal	ch_bytecnt	:int3_a;
signal	ch_drqx		:std_logic_vector(3 downto 0);
signal	ch_xrm,ch_dtype,ch_size,ch_chain,ch_reqgs,ch_mac,ch_dac	:slv2_a;
signal	ch_dps,ch_dir,ch_cnt,ch_hlt	:std_logic_vector(3 downto 0);
signal	ch_pri		:slv2_a;

-- the store: every channel's address and count registers, read and written at row sel
type slv32_a is array(0 to 3) of std_logic_vector(31 downto 0);
signal	MAR_s,DAR_s,BAR_s	:slv32_a;
signal	MTC_s,BTC_s			:slv16_a;
signal	mtc_zero			:std_logic_vector(3 downto 0) := (others=>'1');
attribute ramstyle	:string;
attribute ramstyle of MAR_s	:signal is "MLAB, no_rw_check";
attribute ramstyle of DAR_s	:signal is "MLAB, no_rw_check";
attribute ramstyle of BAR_s	:signal is "MLAB, no_rw_check";
attribute ramstyle of MTC_s	:signal is "MLAB, no_rw_check";
attribute ramstyle of BTC_s	:signal is "MLAB, no_rw_check";
signal	sel		:integer range 0 to 3;
signal	cpuch	:integer range 0 to 3;
signal	MAR,DAR,BAR	:std_logic_vector(31 downto 0);
signal	MTC,BTC		:std_logic_vector(15 downto 0);
signal	s_mtc0,s_btc0	:std_logic;

-- the engine: the arbiter's channel, its mode as the engine sees it
signal	e		:integer range 0 to 3;
signal	eon		:std_logic;		-- a channel has the bus and the engine runs its sequence
signal	E_STATE	:dma_state_t;
signal	E_err,E_chactive,E_drqx,E_dps,E_dir,E_cnt,E_hlt	:std_logic;
signal	E_bytecnt	:integer range 0 to 3;
signal	E_xrm,E_dtype,E_size,E_chain,E_reqg,E_mac,E_dac	:std_logic_vector(1 downto 0);
signal	packen	:std_logic;

-- the engine's registers (one set: a channel's are idle whenever it hasn't the bus)
signal	BUSADDR	:std_logic_vector(23 downto 0);
signal	TXDAT	:std_logic_vector(31 downto 0);
signal	l32_step	:integer range 0 to 5;
signal	e_outdat	:std_logic_vector(15 downto 0);
signal	e_doe,e_as,e_rwn,e_uds,e_lds,e_dack,e_drd,e_dwr	:std_logic;
signal	b_indatl	:std_logic_vector(15 downto 0);

-- the arithmetic asked for, done at the next edge on row sel (still the same channel's then)
type mar_op_t is (MO_NONE,MO_INCB,MO_INCW,MO_INCL,MO_DECB,MO_DECW,MO_DEC3,MO_DECL,MO_LOADH,MO_LOADL,MO_BAR);
type dar_op_t is (DO_NONE,DO_INC8,DO_DEC8,DO_INCL,DO_DECL,DO_DEC6,DO_DEC3,DO_INCW,DO_DECW,DO_INCB,DO_DECB);
type mtc_op_t is (TO_NONE,TO_DEC,TO_DEC2,TO_LOAD,TO_BTC);
type bar_op_t is (BO_NONE,BO_LOADH,BO_LOADL,BO_INC);
signal	mar_op	:mar_op_t;
signal	dar_op	:dar_op_t;
signal	mtc_op	:mtc_op_t;
signal	bar_op	:bar_op_t;
signal	btc_dec	:std_logic;
signal	mar_step,mar_add,dar_step,dar_add	:std_logic_vector(31 downto 0);
signal	mtc_sub	:std_logic_vector(15 downto 0);
signal	asum,abase,aoff	:std_logic_vector(23 downto 0);		-- the engine's one address adder

-- the engine's sequence, worked out for its channel
signal	n_state	:dma_state_t;
signal	n_br_set,n_br_clr,n_rw_set,n_bc_wr,n_ic,n_bs,n_cc,n_mb	:std_logic;
signal	n_bc	:integer range 0 to 3;
signal	n_BUSADDR	:std_logic_vector(23 downto 0);
signal	n_TXDAT	:std_logic_vector(31 downto 0);
signal	n_l32	:integer range 0 to 5;
signal	n_outdat	:std_logic_vector(15 downto 0);
signal	n_doe,n_as,n_rwn,n_uds,n_lds,n_dack,n_drd,n_dwr	:std_logic;
signal	n_mar_op	:mar_op_t;
signal	n_dar_op	:dar_op_t;
signal	n_mtc_op	:mtc_op_t;
signal	n_bar_op	:bar_op_t;
signal	n_btc_dec	:std_logic;
signal	link_baerr,load_merr	:std_logic;

component dma63450_ch
port(
	regaddr	:in std_logic_vector(5 downto 0);
	regrdat	:out std_logic_vector(15 downto 0);
	regwdat	:in std_logic_vector(15 downto 0);
	regwr	:in std_logic_vector(1 downto 0);
	prot	:out std_logic;
	s_mtc0	:in std_logic;
	s_btc0	:in std_logic;
	s_mar0	:in std_logic;
	s_dar0	:in std_logic;
	s_bar0	:in std_logic;
	mtc_zero:in std_logic;
	irq			:out std_logic;
	ivect		:out std_logic_vector(7 downto 0);
	busreq		:out std_logic;
	busact		:in std_logic;
	buschk		:out std_logic;
	reqg		:out std_logic;
	bt			:out std_logic_vector(1 downto 0);
	br			:out std_logic_vector(1 downto 0);
	pri			:out std_logic_vector(1 downto 0);
	drq			:in std_logic;
	pcli		:in std_logic;
	pclo		:out std_logic;
	donei		:in std_logic;
	doneo		:out std_logic;
	o_state		:out dma_state_t;
	o_reqwait	:out std_logic;
	o_err		:out std_logic;
	o_chactive	:out std_logic;
	o_bytecnt	:out integer range 0 to 3;
	o_drqx		:out std_logic;
	o_xrm		:out std_logic_vector(1 downto 0);
	o_dtype		:out std_logic_vector(1 downto 0);
	o_dps		:out std_logic;
	o_dir		:out std_logic;
	o_size		:out std_logic_vector(1 downto 0);
	o_chain		:out std_logic_vector(1 downto 0);
	o_reqgs		:out std_logic_vector(1 downto 0);
	o_mac		:out std_logic_vector(1 downto 0);
	o_dac		:out std_logic_vector(1 downto 0);
	o_cnt		:out std_logic;
	o_hlt		:out std_logic;
	e_state		:in dma_state_t;
	e_br_set	:in std_logic;
	e_br_clr	:in std_logic;
	e_rw_set	:in std_logic;
	e_bc_wr		:in std_logic;
	e_bc		:in integer range 0 to 3;
	e_ic		:in std_logic;
	e_bs		:in std_logic;
	e_cc		:in std_logic;
	e_mb		:in std_logic;
	e_link_baerr:in std_logic;
	e_load_merr	:in std_logic;
	clk			:in std_logic;
	ce          :in std_logic := '1';
	is_ch3		:in std_logic;
	scsi_mode	:in std_logic := '0';
	rstn		:in std_logic;
	sabevt_out	:out std_logic := '0';
	ss_sh		:in std_logic := '0';
	ss_cap		:in std_logic := '0';
	ss_com		:in std_logic := '0';
	ss_si		:in std_logic := '0';
	ss_so		:out std_logic
);
end component;

signal	chpri	:slv2_a;
signal	chbt,chbr	:slv2_a;
signal	chsab	:std_logic_vector(3 downto 0);
signal	drqv,pcliv	:std_logic_vector(3 downto 0);
signal	is3v	:std_logic_vector(3 downto 0);
signal	scsiv	:std_logic_vector(3 downto 0);
signal	st_rd	:std_logic_vector(15 downto 0);
signal	is_st	:std_logic;
signal	rdat_v	:slv16_a;

-- the save state's chain: the channels in turn (one left out passes it on), the arbiter, then the image
constant CH_CLEN	:integer := 99;
signal	ch_si,ch_so	:std_logic_vector(3 downto 0);
signal	c_arb,c_bw	:std_logic;
signal	ss_img	:std_logic_vector(21 downto 0);		-- actch, bwcount, brcount

begin
	dtc <= '0';

	rd<=b_rd when addrin(23 downto 8)=BASEADDR else '0';
	wr<=b_wr when addrin(23 downto 8)=BASEADDR else "00";

	regrdv(0)<=	rd when addrin(7 downto 6)="00" else '0';
	regrdv(1)<=	rd when addrin(7 downto 6)="01" else '0';
	regrdv(2)<=	rd when addrin(7 downto 6)="10" else '0';
	regrdv(3)<=	rd when addrin(7 downto 6)="11" else '0';

	regwhv(0)<=	wr(1) when addrin(7 downto 6)="00" else '0';
	regwhv(1)<=	wr(1) when addrin(7 downto 6)="01" else '0';
	regwhv(2)<=	wr(1) when addrin(7 downto 6)="10" else '0';
	regwhv(3)<=	wr(1) when addrin(7 downto 6)="11" else '0';

	regwlv(0)<=	wr(0) when addrin(7 downto 6)="00" else '0';
	regwlv(1)<=	wr(0) when addrin(7 downto 6)="01" else '0';
	regwlv(2)<=	wr(0) when addrin(7 downto 6)="10" else '0';
	regwlv(3)<=	wr(0) when addrin(7 downto 6)="11" else '0';

	regw_v(0)<=regwhv(0) & regwlv(0);
	regw_v(1)<=regwhv(1) & regwlv(1);
	regw_v(2)<=regwhv(2) & regwlv(2);
	regw_v(3)<=regwhv(3) & regwlv(3);

	pri0(3 downto 2)<=chpri(0);
	pri1(3 downto 2)<=chpri(1);
	pri2(3 downto 2)<=chpri(2);
	pri3(3 downto 2)<=chpri(3);

	-- the arbiter, upstream's
	process(clk,rstn)
	variable	channel	:integer range 0 to 4;
	variable	c_pri	:std_logic_vector(3 downto 0);
	variable	n_pri	:std_logic_vector(3 downto 0);
	variable ss_v	:std_logic_vector(12 downto 0);
	begin
		if rising_edge(clk) then
			if(rstn='0')then
				pri0(1 downto 0)<="00";
				pri1(1 downto 0)<="00";
				pri2(1 downto 0)<="00";
				pri3(1 downto 0)<="00";
				actch<=4;
				busactv<=(others=>'0');
			elsif(ss_com='1')then
				actch<=conv_integer(ss_img(21 downto 19));
			elsif(ss_sh='1')then
				ss_v := pri0(1 downto 0) & pri1(1 downto 0) & pri2(1 downto 0) & pri3(1 downto 0) & busactv & ch_so(3);
				pri0(1 downto 0)<=ss_v(11 downto 10);
				pri1(1 downto 0)<=ss_v(9 downto 8);
				pri2(1 downto 0)<=ss_v(7 downto 6);
				pri3(1 downto 0)<=ss_v(5 downto 4);
				busactv<=ss_v(3 downto 0);
			elsif(ce = '1')then
				c_pri:="1111";
				channel:=4;
				for i in 0 to 3 loop
					case i is
					when 0 =>
						n_pri:=pri0;
					when 1 =>
						n_pri:=pri1;
					when 2 =>
						n_pri:=pri2;
					when 3 =>
						n_pri:=pri3;
					when others =>
						n_pri:="1111";
					end case;
					if(busreqv(i)='1' and (reqgv(i)='0' or bren='1') and n_pri<=c_pri)then
						channel:=i;
						c_pri:=n_pri;
					end if;
				end loop;
				if(buschkv(actch)='1' or busreqv(actch)='0')then
						actch<=channel;
						case channel is
						when 0 =>
							busactv<="0001";
							pri0(1 downto 0)<="11";
							if(pri1(1 downto 0)/="00")then
								pri1(1 downto 0)<=pri1(1 downto 0)-"01";
							end if;
							if(pri2(1 downto 0)/="00")then
								pri2(1 downto 0)<=pri2(1 downto 0)-"01";
							end if;
							if(pri3(1 downto 0)/="00")then
								pri3(1 downto 0)<=pri3(1 downto 0)-"01";
							end if;
						when 1 =>
							busactv<="0010";
							pri1(1 downto 0)<="11";
							if(pri0(1 downto 0)/="00")then
								pri0(1 downto 0)<=pri0(1 downto 0)-"01";
							end if;
							if(pri2(1 downto 0)/="00")then
								pri2(1 downto 0)<=pri2(1 downto 0)-"01";
							end if;
							if(pri3(1 downto 0)/="00")then
								pri3(1 downto 0)<=pri3(1 downto 0)-"01";
							end if;
						when 2 =>
							busactv<="0100";
							pri2(1 downto 0)<="11";
							if(pri0(1 downto 0)/="00")then
								pri0(1 downto 0)<=pri0(1 downto 0)-"01";
							end if;
							if(pri1(1 downto 0)/="00")then
								pri1(1 downto 0)<=pri1(1 downto 0)-"01";
							end if;
							if(pri3(1 downto 0)/="00")then
								pri3(1 downto 0)<=pri3(1 downto 0)-"01";
							end if;
						when 3 =>
							busactv<="1000";
							pri3(1 downto 0)<="11";
							if(pri0(1 downto 0)/="00")then
								pri0(1 downto 0)<=pri0(1 downto 0)-"01";
							end if;
							if(pri1(1 downto 0)/="00")then
								pri1(1 downto 0)<=pri1(1 downto 0)-"01";
							end if;
							if(pri2(1 downto 0)/="00")then
								pri2(1 downto 0)<=pri2(1 downto 0)-"01";
							end if;
						when others =>
							busactv<="0000";
						end case;
				end if;
			end if;
		end if;
	end process;

	-- the channels
	drqv<=drq3 & drq2 & drq1 & drq0;
	is3v<="1000";
	scsiv<="00" & scsi_mode & '0';		-- upstream gives SCSI mode to channel 1 alone
	pcliv<=pcli3 & pcli2 & pcli1 & pcli0;

	g_ch: for i in 0 to 3 generate
		g_on: if i/=1 or HAS_CH1 generate
		ch: dma63450_ch port map(
			regaddr		=>addrin(5 downto 0),
			regrdat		=>regrdat_v(i),
			regwdat		=>b_din,
			regwr		=>regw_v(i),
			prot		=>prot_v(i),
			s_mtc0		=>s_mtc0,
			s_btc0		=>s_btc0,
			s_mar0		=>MAR(0),
			s_dar0		=>DAR(0),
			s_bar0		=>BAR(0),
			mtc_zero	=>mtc_zero(i),
			irq			=>irqv(i),
			ivect		=>ivect_v(i),
			busreq		=>busreqv(i),
			busact		=>busactv(i),
			buschk		=>buschkv(i),
			reqg		=>reqgv(i),
			bt			=>chbt(i),
			br			=>chbr(i),
			pri			=>chpri(i),
			drq			=>drqv(i),
			pcli		=>pcliv(i),
			pclo		=>pclov(i),
			donei		=>donei,
			doneo		=>donev(i),
			o_state		=>ch_state(i),
			o_reqwait	=>ch_reqwait(i),
			o_err		=>ch_err(i),
			o_chactive	=>ch_act(i),
			o_bytecnt	=>ch_bytecnt(i),
			o_drqx		=>ch_drqx(i),
			o_xrm		=>ch_xrm(i),
			o_dtype		=>ch_dtype(i),
			o_dps		=>ch_dps(i),
			o_dir		=>ch_dir(i),
			o_size		=>ch_size(i),
			o_chain		=>ch_chain(i),
			o_reqgs		=>ch_reqgs(i),
			o_mac		=>ch_mac(i),
			o_dac		=>ch_dac(i),
			o_cnt		=>ch_cnt(i),
			o_hlt		=>ch_hlt(i),
			e_state		=>n_state,
			e_br_set	=>n_br_set,
			e_br_clr	=>n_br_clr,
			e_rw_set	=>n_rw_set,
			e_bc_wr		=>n_bc_wr,
			e_bc		=>n_bc,
			e_ic		=>n_ic,
			e_bs		=>n_bs,
			e_cc		=>n_cc,
			e_mb		=>n_mb,
			e_link_baerr=>link_baerr,
			e_load_merr	=>load_merr,
			clk			=>clk,
			ce          =>ce,
			is_ch3		=>is3v(i),
			scsi_mode	=>scsiv(i),
			rstn		=>rstn,
			sabevt_out	=>chsab(i),
			ss_sh		=>ss_sh,
			ss_cap		=>ss_cap,
			ss_com		=>ss_com,
			ss_si		=>ch_si(i),
			ss_so		=>ch_so(i)
		);
		end generate;
		g_off: if not(i/=1 or HAS_CH1) generate
			regrdat_v(i)<=(others=>'0'); prot_v(i)<='1'; irqv(i)<='0'; ivect_v(i)<=(others=>'0');
			busreqv(i)<='0'; buschkv(i)<='0'; reqgv(i)<='0'; chbt(i)<="00"; chbr(i)<="00"; chpri(i)<="00";
			pclov(i)<='0'; donev(i)<='0'; ch_state(i)<=ST_IDLE; ch_reqwait(i)<='0'; ch_err(i)<='0';
			ch_act(i)<='0'; ch_bytecnt(i)<=0; ch_drqx(i)<='0'; ch_xrm(i)<="00"; ch_dtype(i)<="00";
			ch_dps(i)<='0'; ch_dir(i)<='0'; ch_size(i)<="00"; ch_chain(i)<="00"; ch_reqgs(i)<="00";
			ch_mac(i)<="00"; ch_dac(i)<="00"; ch_cnt(i)<='0'; ch_hlt(i)<='0'; chsab(i)<='0';
			ch_so(i)<=ch_si(i);
		end generate;
	end generate;

	ch_si<=ch_so(2 downto 0) & ss_si;

	gc_bt<=chbt(3);
	gc_br<=chbr(3);
	ch3_sabevt<=chsab(3);
	pclo0<=pclov(0);
	pclo1<=pclov(1);
	pclo2<=pclov(2);
	pclo3<=pclov(3);
	doneo0<=donev(0);
	doneo1<=donev(1);
	doneo2<=donev(2);
	doneo3<=donev(3);

	busreqv(4)<='1';
	process(clk,rstn)
	variable ss_v	:std_logic_vector(1 downto 0);
	begin
		if rising_edge(clk) then
			if(rstn='0')then
				lm_as<='0';
			elsif(ss_sh='1')then
				ss_v := lm_as & c_arb;
				lm_as<=ss_v(0);
			elsif(ce = '1')then
				lm_as<=m_as;
			end if;
		end if;
	end process;
	buschkv(4)<='1' when (lm_as='0' and m_as='1') else '0';

        int<=irqv(3) or irqv(2) or irqv(1) or irqv(0);

        process(irqv,pri0,pri1,pri2,pri3,ivect_v)
        variable c_pri   :std_logic_vector(3 downto 0);
        variable n_pri   :std_logic_vector(3 downto 0);
        variable channel :integer range 0 to 4;
        begin
                c_pri:="1111";
                channel:=4;
                for i in 0 to 3 loop
                        case i is
                        when 0 =>
                                n_pri:=pri0;
                        when 1 =>
                                n_pri:=pri1;
                        when 2 =>
                                n_pri:=pri2;
                        when 3 =>
                                n_pri:=pri3;
                        when others =>
                                n_pri:="1111";
                        end case;
                        if(irqv(i)='1' and n_pri<=c_pri)then
                                channel:=i;
                                c_pri:=n_pri;
                        end if;
                end loop;

                case channel is
                when 0 =>
                        ivect<=ivect_v(0);
                when 1 =>
                        ivect<=ivect_v(1);
                when 2 =>
                        ivect<=ivect_v(2);
                when 3 =>
                        ivect<=ivect_v(3);
                when others =>
                        ivect<=x"00";
                end case;
        end process;

	-- the save state's chain, on from the arbiter, and the image of the numbers
	c_arb<=pri0(1 downto 0)(1);
	c_bw<=lrar_allow;
	process(clk)begin
		if rising_edge(clk) then
			if(ss_cap='1')then
				ss_img<=n2v(actch,3) & n2v(bwcount,11) & n2v(brcount,8);
			elsif(ss_sh='1')then
				ss_img<=ss_img(20 downto 0) & c_bw;
			end if;
		end if;
	end process;
	ss_so<=ss_img(21);
	ss_clen<=n2v(CH_CLEN*3+36,11) when not HAS_CH1 else n2v(CH_CLEN*4+36,11);

	-- the store's row: the channel on the bus, else the one the CPU addresses (the save state's port's,
	-- while it has it)
	cpuch<=conv_integer(addrin(7 downto 6));
	sel<=conv_integer(ss_pa(4 downto 3)) when ss_pen='1' else actch when actch/=4 else cpuch;
	ss_pq<=	MAR(31 downto 16) when ss_pa(2 downto 0)="000" else
			MAR(15 downto 0) when ss_pa(2 downto 0)="001" else
			DAR(31 downto 16) when ss_pa(2 downto 0)="010" else
			DAR(15 downto 0) when ss_pa(2 downto 0)="011" else
			BAR(31 downto 16) when ss_pa(2 downto 0)="100" else
			BAR(15 downto 0) when ss_pa(2 downto 0)="101" else
			MTC when ss_pa(2 downto 0)="110" else
			BTC;
	MAR<=MAR_s(sel);
	DAR<=DAR_s(sel);
	BAR<=BAR_s(sel);
	MTC<=MTC_s(sel);
	BTC<=BTC_s(sel);
	s_mtc0<='1' when MTC=x"0000" else '0';
	s_btc0<='1' when BTC=x"0000" else '0';

	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				b_indatl<=(others=>'0');
			elsif(ce = '1')then
				b_indatl<=b_din;
			end if;
		end if;
	end process;

	-- the store's writes: the CPU's to the addressed channel, then the engine's arithmetic, as upstream
	-- orders them in each register's process (the arithmetic wins)
	process(clk)
	variable	cw	:std_logic_vector(1 downto 0);
	variable	ra	:std_logic_vector(4 downto 0);
	variable	vMAR,vDAR,vBAR	:std_logic_vector(31 downto 0);
	variable	vMTC,vBTC		:std_logic_vector(15 downto 0);
	variable	wMTC	:std_logic;
	begin
		if rising_edge(clk) then
			if(ce = '1' and rstn='1')then
				vMAR:=MAR; vDAR:=DAR; vBAR:=BAR; vMTC:=MTC; vBTC:=BTC;
				wMTC:='0';
				ra:=addrin(5 downto 1);
				if(cpuch=sel)then
					cw:=regw_v(cpuch);
				else
					cw:="00";
				end if;
				if(prot_v(cpuch)='0')then
					if(ra="00101")then
						if(cw(1)='1')then vMTC(15 downto 8):=b_din(15 downto 8); wMTC:='1'; end if;
						if(cw(0)='1')then vMTC(7 downto 0):=b_din(7 downto 0); wMTC:='1'; end if;
					end if;
					if(ra="00110")then
						if(cw(1)='1')then vMAR(31 downto 24):=b_din(15 downto 8); end if;
						if(cw(0)='1')then vMAR(23 downto 16):=b_din(7 downto 0); end if;
					elsif(ra="00111")then
						if(cw(1)='1')then vMAR(15 downto 8):=b_din(15 downto 8); end if;
						if(cw(0)='1')then vMAR(7 downto 0):=b_din(7 downto 0); end if;
					end if;
					if(ra="01010")then
						if(cw(1)='1')then vDAR(31 downto 24):=b_din(15 downto 8); end if;
						if(cw(0)='1')then vDAR(23 downto 16):=b_din(7 downto 0); end if;
					elsif(ra="01011")then
						if(cw(1)='1')then vDAR(15 downto 8):=b_din(15 downto 8); end if;
						if(cw(0)='1')then vDAR(7 downto 0):=b_din(7 downto 0); end if;
					end if;
				end if;
				if(ra="01101")then
					if(cw(1)='1')then vBTC(15 downto 8):=b_din(15 downto 8); end if;
					if(cw(0)='1')then vBTC(7 downto 0):=b_din(7 downto 0); end if;
				end if;
				if(ra="01110")then
					if(cw(1)='1')then vBAR(31 downto 24):=b_din(15 downto 8); end if;
					if(cw(0)='1')then vBAR(23 downto 16):=b_din(7 downto 0); end if;
				elsif(ra="01111")then
					if(cw(1)='1')then vBAR(15 downto 8):=b_din(15 downto 8); end if;
					if(cw(0)='1')then vBAR(7 downto 0):=b_din(7 downto 0); end if;
				end if;

				-- one adder a register, its step chosen by the operation
				case mtc_op is
				when TO_DEC | TO_DEC2 =>	vMTC:=mtc_sub; wMTC:='1';
				when TO_LOAD =>	vMTC:=b_indatl; wMTC:='1';
				when TO_BTC =>	vMTC:=BTC; wMTC:='1';
				when others =>
				end case;
				case mar_op is
				when MO_NONE =>
				when MO_LOADH =>	vMAR(31 downto 16):=b_indatl;
				when MO_LOADL =>	vMAR(15 downto 0):=b_indatl;
				when MO_BAR =>	vMAR:=BAR;
				when others =>	vMAR:=mar_add;
				end case;
				if(dar_op/=DO_NONE)then
					vDAR:=dar_add;
				end if;
				if(btc_dec='1')then
					vBTC:=BTC-x"0001";
				end if;
				case bar_op is
				when BO_LOADH =>	vBAR(31 downto 16):=b_indatl;
				when BO_LOADL =>	vBAR(15 downto 0):=b_indatl;
				when BO_INC =>	vBAR:=BAR+x"00000006";
				when others =>
				end case;

				MAR_s(sel)<=vMAR;
				DAR_s(sel)<=vDAR;
				BAR_s(sel)<=vBAR;
				MTC_s(sel)<=vMTC;
				BTC_s(sel)<=vBTC;
				if(wMTC='1')then
					if(vMTC=x"0000")then
						mtc_zero(sel)<='1';
					else
						mtc_zero(sel)<='0';
					end if;
				end if;
			elsif(ss_pwr='1')then
				-- the save state's port: a word into the row it has
				case ss_pa(2 downto 0) is
				when "000" => MAR_s(sel)<=ss_pd & MAR(15 downto 0);
				when "001" => MAR_s(sel)<=MAR(31 downto 16) & ss_pd;
				when "010" => DAR_s(sel)<=ss_pd & DAR(15 downto 0);
				when "011" => DAR_s(sel)<=DAR(31 downto 16) & ss_pd;
				when "100" => BAR_s(sel)<=ss_pd & BAR(15 downto 0);
				when "101" => BAR_s(sel)<=BAR(31 downto 16) & ss_pd;
				when "110" =>
					MTC_s(sel)<=ss_pd;
					if(ss_pd=x"0000")then mtc_zero(sel)<='1'; else mtc_zero(sel)<='0'; end if;
				when others => BTC_s(sel)<=ss_pd;
				end case;
			end if;
		end if;
	end process;

	-- the steps of the store's arithmetic
	mar_step<=	x"00000001" when mar_op=MO_INCB else
				x"00000002" when mar_op=MO_INCW else
				x"00000004" when mar_op=MO_INCL else
				x"ffffffff" when mar_op=MO_DECB else
				x"fffffffe" when mar_op=MO_DECW else
				x"fffffffd" when mar_op=MO_DEC3 else
				x"fffffffc";
	mar_add<=MAR+mar_step;
	dar_step<=	x"00000008" when dar_op=DO_INC8 else
				x"fffffff8" when dar_op=DO_DEC8 else
				x"00000004" when dar_op=DO_INCL else
				x"fffffffc" when dar_op=DO_DECL else
				x"fffffffa" when dar_op=DO_DEC6 else
				x"fffffffd" when dar_op=DO_DEC3 else
				x"00000002" when dar_op=DO_INCW else
				x"fffffffe" when dar_op=DO_DECW else
				x"00000001" when dar_op=DO_INCB else
				x"ffffffff";
	dar_add<=DAR+dar_step;
	mtc_sub<=MTC-x"0002" when mtc_op=TO_DEC2 else MTC-x"0001";

	-- the engine's channel and its mode
	e<=actch when actch/=4 else 0;
	E_STATE<=ch_state(e);
	E_err<=ch_err(e);
	E_chactive<=ch_act(e);
	E_drqx<=ch_drqx(e);
	E_dps<=ch_dps(e);
	E_dir<=ch_dir(e);
	E_cnt<=ch_cnt(e);
	E_hlt<=ch_hlt(e);
	E_bytecnt<=ch_bytecnt(e);
	E_xrm<=ch_xrm(e);
	E_dtype<=ch_dtype(e);
	E_size<=ch_size(e);
	E_chain<=ch_chain(e);
	E_reqg<=ch_reqgs(e);
	E_mac<=ch_mac(e);
	E_dac<=ch_dac(e);
	eon<='1' when actch/=4 and E_err='0' and ch_reqwait(e)='0' and
	              E_STATE/=ST_IDLE and E_STATE/=ST_RQWAIT else '0';

	packen<=	'0' when E_size/="00" else
				'0' when E_dps='0' else
				'0' when MTC<x"0002" else
				'1' when DAR(0)='0' and MAR(0)='0' and E_dac(1)='0' and E_mac(1)='0' else
				'1' when DAR(0)='1' and MAR(0)='1' and E_dac(1)='1' and E_mac(1)='1' else
				'0';

	abase<=BUSADDR when E_STATE=ST_L32_ACK else BAR(23 downto 0);
	aoff<=	x"000002" when E_STATE=ST_L32_ACK or E_STATE=ST_CHAINHA else
			x"000004" when E_STATE=ST_CHAINLA else
			x"000006" when E_STATE=ST_CHAINCA else
			x"000008";
	asum<=abase+aoff;

	link_baerr<='1' when E_STATE=ST_NBLOCK and E_chain="11" and
	                    BAR/=x"00000000" and BAR(0)='1' else '0';
	load_merr<='1' when (mtc_op=TO_LOAD and b_indatl=x"0000") or
	                    (mtc_op=TO_BTC and BTC=x"0000") else '0';

	-- the sequence, as dma1ch's, for the engine's channel: what it would do at the next edge
	process(E_STATE,E_chactive,E_drqx,E_dps,E_dir,E_cnt,E_hlt,E_bytecnt,E_xrm,E_dtype,E_size,E_chain,E_reqg,
	        E_mac,E_dac,packen,MAR,DAR,BAR,MTC,BTC,BUSADDR,asum,TXDAT,l32_step,e_outdat,e_doe,e_as,e_rwn,e_uds,e_lds,
	        e_dack,e_drd,e_dwr,b_ack,b_din)
	variable st		:dma_state_t;
	variable br_set,br_clr,rw_set,bc_wr,ic,bs,cc,mb	:std_logic;
	variable bc		:integer range 0 to 3;
	variable vBUS	:std_logic_vector(23 downto 0);
	variable vTX	:std_logic_vector(31 downto 0);
	variable vl32	:integer range 0 to 5;
	variable vout	:std_logic_vector(15 downto 0);
	variable vdoe,vas,vrwn,vuds,vlds,vdack,vdrd,vdwr	:std_logic;
	variable mo		:mar_op_t;
	variable dop	:dar_op_t;
	variable tco	:mtc_op_t;
	variable bo		:bar_op_t;
	variable bd		:std_logic;

	procedure next_req is
	begin
		if(E_hlt='1')then
			br_clr:='1';
			st:=ST_RQWAIT;
		else
		case E_reqg is
		when "00" | "01" =>
			st:=ST_BUSWAIT;
			rw_set:='1';
		when "10" | "11" =>
			if(E_xrm="00" and E_drqx='1')then
				st:=ST_BUSWAIT;
				rw_set:='1';
			else
				br_clr:='1';
				st:=ST_RQWAIT;
			end if;
		when others =>
		end case;
		end if;
	end procedure;

	procedure block_end is
	begin
		if(E_cnt='1')then
			bs:='1';
			st:=ST_NBLOCK;
		elsif(E_chain(1)='1')then
			st:=ST_NBLOCK;
		else
			br_clr:='1';
			ic:='1';
			st:=ST_IDLE;
		end if;
	end procedure;

	begin
		st:=E_STATE;
		br_set:='0'; br_clr:='0'; rw_set:='0'; bc_wr:='0'; bc:=E_bytecnt;
		ic:='0'; bs:='0'; cc:='0'; mb:='0';
		vBUS:=BUSADDR; vTX:=TXDAT; vl32:=l32_step; vout:=e_outdat;
		vdoe:=e_doe; vas:=e_as; vrwn:=e_rwn; vuds:=e_uds; vlds:=e_lds;
		vdack:=e_dack; vdrd:=e_drd; vdwr:=e_dwr;
		mo:=MO_NONE; dop:=DO_NONE; tco:=TO_NONE; bo:=BO_NONE; bd:='0';

		case E_STATE is
		when ST_BUSWAIT =>
			br_set:='1';
			if(E_dtype(1)='1')then
				if(E_dir='0')then
					vBUS:=MAR(23 downto 0);
					vas:='0';
					vrwn:='1';
					if(E_dps='1')then
						vlds:='0';
						vuds:='0';
					else
						vuds:=MAR(0);
						vlds:=not MAR(0);
					end if;
				else
					vdack:='1';
					vdrd:='1';
					vBUS:=MAR(23 downto 0);
					vlds:='0';
				end if;
			else
				if(E_dps='0' and E_size="10")then
					vl32:=0;
					if(E_dir='0')then
						vBUS:=MAR(23 downto 0);
					else
						vBUS:=DAR(23 downto 0);
					end if;
					st:=ST_L32_SETUP;
				else
					if(E_dir='0')then
						vBUS:=MAR(23 downto 0);
					else
						vBUS:=DAR(23 downto 0);
					end if;
					vas:='0';
					vrwn:='1';
					vuds:='0';
					vlds:='0';
					st:=ST_READ;
				end if;
			end if;
		when ST_READ =>
			if(E_dtype(1)='1')then
				if(E_dir='1')then
					if(E_dps='1')then
						vuds:='0';
						vlds:='0';
					else
						vuds:=MAR(0);
						vlds:=not MAR(0);
					end if;
					st:=ST_WRITE;
				else
					if(b_ack='0')then
						vdack:='1';
						vdwr:='1';
						st:=ST_WRITE;
					end if;
				end if;
			else
				if(b_ack='0')then
					vas:='1';
					vrwn:='1';
					vuds:='1';
					vlds:='1';
					if(E_dir='0')then
						vBUS:=DAR(23 downto 0);
						if(MAR(0)='0')then
							vTX(7 downto 0):=b_din(15 downto 8);
						else
							vTX(7 downto 0):=b_din(7 downto 0);
						end if;
					else
						vBUS:=MAR(23 downto 0);
						if(DAR(0)='0')then
							vTX(7 downto 0):=b_din(15 downto 8);
						else
							vTX(7 downto 0):=b_din(7 downto 0);
						end if;
					end if;
					if((E_size="01" or E_size="10" or packen='1') and
					   not (E_dps='0' and E_size="10"))then
						vTX(15 downto 0):=b_din;
					end if;
					st:=ST_CHDIR;
				end if;
			end if;
		when ST_CHDIR =>
			vas:='0';
			vrwn:='0';
			if(E_dps='0' and E_size="10")then
				if(E_dir='0')then
					vuds:=DAR(0);
					vlds:=not DAR(0);
				else
					vuds:=MAR(0);
					vlds:=not MAR(0);
				end if;
				vout:=TXDAT(7 downto 0) & TXDAT(7 downto 0);
				vdoe:='1';
			elsif(E_size="01" or E_size="10" or packen='1')then
				vuds:='0';
				vlds:='0';
				vout:=TXDAT(15 downto 0);
				vdoe:='1';
			else
				if(E_dir='0')then
					vuds:=DAR(0);
					vlds:=not DAR(0);
				else
					vuds:=MAR(0);
					vlds:=not MAR(0);
				end if;
				vout:=TXDAT(7 downto 0) & TXDAT(7 downto 0);
				vdoe:='1';
			end if;
			st:=ST_WRITE;
		when ST_WRITE =>
			if((E_dtype(1)='1' and E_dir='0') or b_ack='0')then
				vas:='1';
				vrwn:='1';
				vuds:='1';
				vlds:='1';
				vdoe:='0';
				vdrd:='0';
				vdwr:='0';
				st:=ST_NEXT;
			end if;
		when ST_L32_SETUP =>
			vas:='0';
			if(E_dir='0')then
				if(l32_step<2)then
					vrwn:='1';
					vuds:='0';
					vlds:='0';
					vdoe:='0';
				else
					case l32_step is
					when 2 =>
						vout:=TXDAT(31 downto 24) & TXDAT(31 downto 24);
					when 3 =>
						vout:=TXDAT(23 downto 16) & TXDAT(23 downto 16);
					when 4 =>
						vout:=TXDAT(15 downto 8) & TXDAT(15 downto 8);
					when others =>
						vout:=TXDAT(7 downto 0) & TXDAT(7 downto 0);
					end case;
					vrwn:='0';
					vuds:=DAR(0);
					vlds:=not DAR(0);
					vdoe:='1';
				end if;
			else
				if(l32_step<4)then
					vrwn:='1';
					vuds:=DAR(0);
					vlds:=not DAR(0);
					vdoe:='0';
				else
					if(l32_step=4)then
						vout:=TXDAT(31 downto 16);
					else
						vout:=TXDAT(15 downto 0);
					end if;
					vrwn:='0';
					vuds:='0';
					vlds:='0';
					vdoe:='1';
				end if;
			end if;
			st:=ST_L32_ACK;
		when ST_L32_ACK =>
			if(b_ack='0')then
				if(E_dir='0')then
					if(l32_step=0)then
						vTX(31 downto 16):=b_din;
					elsif(l32_step=1)then
						vTX(15 downto 0):=b_din;
					end if;
				elsif(l32_step<4)then
					if(DAR(0)='0')then
						case l32_step is
						when 0 => vTX(31 downto 24):=b_din(15 downto 8);
						when 1 => vTX(23 downto 16):=b_din(15 downto 8);
						when 2 => vTX(15 downto 8):=b_din(15 downto 8);
						when others => vTX(7 downto 0):=b_din(15 downto 8);
						end case;
					else
						case l32_step is
						when 0 => vTX(31 downto 24):=b_din(7 downto 0);
						when 1 => vTX(23 downto 16):=b_din(7 downto 0);
						when 2 => vTX(15 downto 8):=b_din(7 downto 0);
						when others => vTX(7 downto 0):=b_din(7 downto 0);
						end case;
					end if;
				end if;
				if((E_dir='0' and (l32_step=0 or (l32_step>=2 and l32_step<5))) or
				   (E_dir='1' and (l32_step<3 or l32_step=4)))then
					vBUS:=asum;
				elsif(E_dir='0' and l32_step=1)then
					vBUS:=DAR(23 downto 0);
				elsif(E_dir='1' and l32_step=3)then
					vBUS:=MAR(23 downto 0);
				end if;
				vas:='1';
				vrwn:='1';
				vuds:='1';
				vlds:='1';
				vdoe:='0';
				if(l32_step=5)then
					tco:=TO_DEC;
					st:=ST_CONT;
				else
					vl32:=l32_step+1;
					st:=ST_L32_SETUP;
				end if;
			end if;
		when ST_NEXT =>
			vdack:='0';
			if(E_size/="10")then
				case E_mac is
				when "01" =>
					if(packen='1')then
						mo:=MO_INCW;
					else
						case E_size is
						when "00" | "11" =>
							mo:=MO_INCB;
						when "01" =>
							mo:=MO_INCW;
						when "10" =>
							mo:=MO_INCL;
						when others =>
						end case;
					end if;
				when "10" =>
					if(packen='1')then
						mo:=MO_DECW;
					else
						case E_size is
						when "00" | "11" =>
							mo:=MO_DECB;
						when "01" =>
							mo:=MO_DECW;
						when "10" =>
							mo:=MO_DECL;
						when others =>
						end case;
					end if;
				when others =>
				end case;

				case E_dac is
				when "01" =>
					if(E_dps='0')then
						dop:=DO_INCW;
					elsif(E_size="01" or packen='1')then
						dop:=DO_INCW;
					elsif(E_size="10")then
						dop:=DO_INCL;
					else
						dop:=DO_INCB;
					end if;
				when "10" =>
					if(E_dps='0')then
						dop:=DO_DECW;
					elsif(E_size="01" or packen='1')then
						dop:=DO_DECW;
					elsif(E_size="10")then
						dop:=DO_DECL;
					else
						dop:=DO_DECB;
					end if;
				when others =>
				end case;
			end if;

			if(E_dps='1')then
				case E_size is
				when "00" | "01" | "11" =>
					if(packen='1')then
						tco:=TO_DEC2;
					else
						tco:=TO_DEC;
					end if;
					if(MTC=x"0001" or (packen='1' and MTC=x"0002"))then
						block_end;
					else
						next_req;
					end if;
				when "10" =>
					bc_wr:='1';
					if(E_bytecnt=2)then
						mo:=MO_DECW;
						dop:=DO_DECW;
						bc:=0;
						tco:=TO_DEC;
						st:=ST_CONT;
					else
						bc:=E_bytecnt+2;
						mo:=MO_INCW;
						dop:=DO_INCW;
						st:=ST_BUSWAIT;
						rw_set:='1';
					end if;
				when others =>
					st:=ST_IDLE;
				end case;
			else				--8bit
				case E_size is
				when "00" | "11" =>
					tco:=TO_DEC;
					if(MTC=x"0001")then
						block_end;
					else
						next_req;
					end if;
				when "01" =>
					bc_wr:='1';
					if(E_bytecnt=1)then
						bc:=0;
						tco:=TO_DEC;
						if(MTC=x"0001")then
							block_end;
						else
							case E_reqg is
							when "00" | "01" =>
								st:=ST_BUSWAIT;
								rw_set:='1';
							when "10" | "11" =>
								br_clr:='1';
								st:=ST_RQWAIT;
							when others =>
							end case;
						end if;
					else
						bc:=E_bytecnt+1;
						next_req;
					end if;
				when "10" =>
					bc_wr:='1';
					if(E_bytecnt=3)then
						mo:=MO_DEC3;
						dop:=DO_DEC6;
						bc:=0;
						tco:=TO_DEC;
						st:=ST_CONT;
					else
						bc:=E_bytecnt+1;
						mo:=MO_INCB;
						dop:=DO_INCW;
						st:=ST_BUSWAIT;
						rw_set:='1';
					end if;
				when others =>
					br_clr:='1';
					st:=ST_IDLE;
				end case;
			end if;
		when ST_NBLOCK =>
			case E_chain is
			when "00" =>
				if(E_cnt='1')then
					tco:=TO_BTC;
					mb:='1';
					mo:=MO_BAR;
					bs:='1';
					cc:='1';
					st:=ST_BUSCONT;
				else
					ic:='1';
					br_clr:='1';
					st:=ST_IDLE;
				end if;
			when "10" =>
				if(BTC=x"0001")then
					ic:='1';
					br_clr:='1';
					st:=ST_IDLE;
				else
					vBUS:=BAR(23 downto 0);
					st:=ST_CHAINH;
				end if;
				bd:='1';
			when "11" =>
				if(BAR=x"00000000")then
					ic:='1';
					br_clr:='1';
					st:=ST_IDLE;
				else
					vBUS:=BAR(23 downto 0);
					st:=ST_CHAINH;
				end if;
			when others =>
				br_clr:='1';
				st:=ST_IDLE;
			end case;
		when ST_CHAINBUSWAIT =>
			if(E_chactive='1')then
				br_set:='1';
				vBUS:=BAR(23 downto 0);
				st:=ST_CHAINH;
			else
				br_clr:='1';
				st:=ST_IDLE;
			end if;
		when ST_CHAINH | ST_CHAINL | ST_CHAINC | ST_CHAINNH | ST_CHAINNL =>
			vas:='0';
			vrwn:='1';
			vuds:='0';
			vlds:='0';
			case E_STATE is
			when ST_CHAINH => st:=ST_CHAINHA;
			when ST_CHAINL => st:=ST_CHAINLA;
			when ST_CHAINC => st:=ST_CHAINCA;
			when ST_CHAINNH => st:=ST_CHAINNHA;
			when others => st:=ST_CHAINNLA;
			end case;
		when ST_CHAINHA =>
			if(b_ack='0')then
				mo:=MO_LOADH;
				vas:='1'; vrwn:='1'; vuds:='1'; vlds:='1';
				vBUS:=asum;
				st:=ST_CHAINL;
			end if;
		when ST_CHAINLA =>
			if(b_ack='0')then
				mo:=MO_LOADL;
				vas:='1'; vrwn:='1'; vuds:='1'; vlds:='1';
				vBUS:=asum;
				st:=ST_CHAINC;
			end if;
		when ST_CHAINCA =>
			if(b_ack='0')then
				tco:=TO_LOAD;
				vas:='1'; vrwn:='1'; vuds:='1'; vlds:='1';
				if(E_chain="11")then
					vBUS:=asum;
					st:=ST_CHAINNH;
				else
					bo:=BO_INC;
					st:=ST_BUSCONT;
				end if;
			end if;
		when ST_CHAINNHA =>
			if(b_ack='0')then
				bo:=BO_LOADH;
				vas:='1'; vrwn:='1'; vuds:='1'; vlds:='1';
				vBUS:=asum;
				st:=ST_CHAINNL;
			end if;
		when ST_CHAINNLA =>
			if(b_ack='0')then
				bo:=BO_LOADL;
				vas:='1'; vrwn:='1'; vuds:='1'; vlds:='1';
				st:=ST_BUSCONT;
			end if;
		when ST_CONT =>
			case E_mac is
			when "01" =>
				if(packen='1')then
					mo:=MO_INCW;
				else
					case E_size is
					when "00" | "11" =>
						mo:=MO_INCB;
					when "01" =>
						mo:=MO_INCW;
					when "10" =>
						mo:=MO_INCL;
					when others =>
					end case;
				end if;
			when "10" =>
				if(packen='1')then
					mo:=MO_DECW;
				else
					case E_size is
					when "00" | "11" =>
						mo:=MO_DECB;
					when "01" =>
						mo:=MO_DECW;
					when "10" =>
						mo:=MO_DECL;
					when others =>
					end case;
				end if;
			when others =>
			end case;

			case E_dac is
			when "01" =>
				if(E_dps='0')then
					if(E_size="10")then
						dop:=DO_INC8;
					else
						dop:=DO_INCW;
					end if;
				elsif(E_size="01" or packen='1')then
					dop:=DO_INCW;
				elsif(E_size="10")then
					dop:=DO_INCL;
				else
					dop:=DO_INCB;
				end if;
			when "10" =>
				if(E_dps='0')then
					if(E_size="10")then
						dop:=DO_DEC8;
					else
						dop:=DO_DECW;
					end if;
				elsif(E_size="01" or packen='1')then
					dop:=DO_DECW;
				elsif(E_size="10")then
					dop:=DO_DECL;
				else
					dop:=DO_DECB;
				end if;
			when others =>
			end case;
			if(MTC=x"0001")then
				block_end;
			else
				next_req;
			end if;
		when ST_BUSCONT =>
			if(E_hlt='1')then
				br_clr:='1';
				st:=ST_RQWAIT;
			else
			case E_reqg is
			when "00" | "01" =>
				st:=ST_BUSWAIT;
				rw_set:='1';
			when others =>
				if(E_xrm="00" and E_drqx='1')then
					st:=ST_BUSWAIT;
					rw_set:='1';
				else
					br_clr:='1';
					st:=ST_RQWAIT;
				end if;
			end case;
			end if;
		when others =>
			st:=ST_IDLE;
		end case;

		n_state<=st;
		n_br_set<=br_set; n_br_clr<=br_clr; n_rw_set<=rw_set; n_bc_wr<=bc_wr; n_bc<=bc;
		n_ic<=ic; n_bs<=bs; n_cc<=cc; n_mb<=mb;
		n_BUSADDR<=vBUS; n_TXDAT<=vTX; n_l32<=vl32; n_outdat<=vout;
		n_doe<=vdoe; n_as<=vas; n_rwn<=vrwn; n_uds<=vuds; n_lds<=vlds;
		n_dack<=vdack; n_drd<=vdrd; n_dwr<=vdwr;
		n_mar_op<=mo; n_dar_op<=dop; n_mtc_op<=tco; n_bar_op<=bo; n_btc_dec<=bd;
	end process;

	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				BUSADDR<=(others=>'0');
				TXDAT<=(others=>'0');
				l32_step<=0;
				e_outdat<=(others=>'0');
				e_doe<='0';
				e_as<='1';
				e_rwn<='1';
				e_uds<='1';
				e_lds<='1';
				e_dack<='0';
				e_drd<='0';
				e_dwr<='0';
				mar_op<=MO_NONE;
				dar_op<=DO_NONE;
				mtc_op<=TO_NONE;
				bar_op<=BO_NONE;
				btc_dec<='0';
			elsif(ce = '1')then
				mar_op<=MO_NONE;
				dar_op<=DO_NONE;
				mtc_op<=TO_NONE;
				bar_op<=BO_NONE;
				btc_dec<='0';
				if(actch/=4 and E_err='1')then
					e_dack<='0';
					e_drd<='0';
					e_dwr<='0';
					e_as<='1';
					e_rwn<='1';
					e_uds<='1';
					e_lds<='1';
					e_doe<='0';
				elsif(eon='1')then
					BUSADDR<=n_BUSADDR;
					TXDAT<=n_TXDAT;
					l32_step<=n_l32;
					e_outdat<=n_outdat;
					e_doe<=n_doe;
					e_as<=n_as;
					e_rwn<=n_rwn;
					e_uds<=n_uds;
					e_lds<=n_lds;
					e_dack<=n_dack;
					e_drd<=n_drd;
					e_dwr<=n_dwr;
					mar_op<=n_mar_op;
					dar_op<=n_dar_op;
					mtc_op<=n_mtc_op;
					bar_op<=n_bar_op;
					btc_dec<=n_btc_dec;
				end if;
			end if;
		end if;
	end process;

	-- the bus, as upstream's mux of the channels gave it
	b_addr<=BUSADDR when actch/=4 else (others=>'0');
	-- a register read: the store's registers from its row (the addressed channel's), the rest the channel's
	is_st<='1' when addrin(5 downto 1)="00101" or addrin(5 downto 1)="00110" or addrin(5 downto 1)="00111" or
	                addrin(5 downto 1)="01010" or addrin(5 downto 1)="01011" or addrin(5 downto 1)="01101" or
	                addrin(5 downto 1)="01110" or addrin(5 downto 1)="01111" else '0';
	st_rd<=	MTC when addrin(5 downto 1)="00101" else
			MAR(31 downto 16) when addrin(5 downto 1)="00110" else
			MAR(15 downto 0) when addrin(5 downto 1)="00111" else
			DAR(31 downto 16) when addrin(5 downto 1)="01010" else
			DAR(15 downto 0) when addrin(5 downto 1)="01011" else
			BTC when addrin(5 downto 1)="01101" else
			BAR(31 downto 16) when addrin(5 downto 1)="01110" else
			BAR(15 downto 0);
	g_rd: for i in 0 to 3 generate
		g_rd_on: if i/=1 or HAS_CH1 generate
			rdat_v(i)<=st_rd when is_st='1' else regrdat_v(i);
		end generate;
		g_rd_off: if not(i/=1 or HAS_CH1) generate
			rdat_v(i)<=(others=>'0');
		end generate;
	end generate;
	b_dout<=e_outdat when actch/=4 else
			rdat_v(0) when regrdv(0)='1' else
			rdat_v(1) when regrdv(1)='1' else
			rdat_v(2) when regrdv(2)='1' else
			rdat_v(3) when regrdv(3)='1' else
			(others=>'0');
	b_doe<=	e_doe when actch/=4 else
			'1' when rd='1' else
			'0';
	b_as<=	e_as when actch/=4 else '1';
	b_rwn<=	e_rwn when actch/=4 else '1';
	b_uds<=	e_uds when actch/=4 else '1';
	b_lds<=	e_lds when actch/=4 else '1';
	b_conte<='0' when actch=4 else '1';
	d_rd<=	e_drd when actch/=4 else '0';
	d_wr<=	e_dwr when actch/=4 else '0';
	dack0<=	e_dack when actch=0 else '0';
	dack1<=	e_dack when actch=1 else '0';
	dack2<=	e_dack when actch=2 else '0';
	dack3<=	e_dack when actch=3 else '0';

	blen<=	16		when gc_bt="00" else
				32		when gc_bt="01" else
				64		when gc_bt="10" else
				128	when gc_bt="11" else
				0;

	bwtotal<=	(blen*2)-1 when gc_br="00" else
					(blen*4)-1 when gc_br="01" else
					(blen*8)-1 when gc_br="10" else
					(blen*16)-1 when gc_br="11" else
					0;

	-- Limited-rate auto-request bandwidth control.
	-- The current sample interval measures non-CPU bus ownership.
	-- Its measured utilization enables or disables limited-rate
	-- auto-requests during the following sample interval.
	bren<='1' when lrar_allow='1' and bwcount<blen else '0';

	process(clk,rstn)
	variable usage_next :integer range 0 to 129;
	variable ss_v	:std_logic_vector(1 downto 0);
	begin
		if rising_edge(clk) then
			if(rstn='0')then
				bwcount<=0;
				brcount<=0;
				lrar_allow<='1';
			elsif(ss_com='1')then
				bwcount<=conv_integer(ss_img(18 downto 8));
				brcount<=conv_integer(ss_img(7 downto 0));
			elsif(ss_sh='1')then
				ss_v := lrar_allow & lm_as;
				lrar_allow<=ss_v(0);
			elsif(ce='1')then
				usage_next:=brcount;

				-- actch/=4 represents DMAC ownership of the system bus.
				-- Saturate above the largest programmable threshold so
				-- that utilization greater than 128 remains detectable.
				if(actch/=4 and usage_next<129)then
					usage_next:=usage_next+1;
				end if;

				if(bwcount<bwtotal)then
					bwcount<=bwcount+1;
					brcount<=usage_next;
				else
					bwcount<=0;
					brcount<=0;

					-- Utilization equal to the programmed limit is allowed.
					-- Only utilization exceeding the limit blocks the next
					-- complete sample interval.
					if(usage_next<=blen)then
						lrar_allow<='1';
					else
						lrar_allow<='0';
					end if;
				end if;
			end if;
		end if;
	end process;

end rtl;
