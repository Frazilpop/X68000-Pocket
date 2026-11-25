-- One channel's control for DMA63450: its mode registers, status, the error checks and the part of its
-- sequence that runs while it waits (idle, waiting for a request, waiting for the bus). Everything it does
-- with the bus, and its address and count registers, is the shared engine's in DMA63450.vhd, which serves
-- the channel the arbiter picked. Rewritten from upstream's dma1ch.vhd (Puu-san, GPL-3.0) to the same
-- behaviour cycle for cycle; the states and the names are dma1ch's.
LIBRARY	IEEE;
USE	IEEE.STD_LOGIC_1164.ALL;
USE	IEEE.STD_LOGIC_UNSIGNED.ALL;

package dma63450_pkg is
	type dma_state_t is(
		ST_IDLE,
		ST_RQWAIT,
		ST_BUSWAIT,
		ST_SETSADDR,
		ST_READ,
		ST_CHDIR,
		ST_WRITE,
		ST_NEXT,
		ST_L32_SETUP,
		ST_L32_ACK,
		ST_NBLOCK,
		ST_CONT,
		ST_CHAINBUSWAIT,
		ST_CHAINH,
		ST_CHAINHA,
		ST_CHAINL,
		ST_CHAINLA,
		ST_CHAINC,
		ST_CHAINCA,
		ST_CHAINNH,
		ST_CHAINNHA,
		ST_CHAINNL,
		ST_CHAINNLA,
		ST_BUSCONT,
		ST_WAIT
	);
end package;

LIBRARY	IEEE;
USE	IEEE.STD_LOGIC_1164.ALL;
USE	IEEE.STD_LOGIC_UNSIGNED.ALL;
USE	work.dma63450_pkg.all;

entity dma63450_ch is
port(
	regaddr	:in std_logic_vector(5 downto 0);
	regrdat	:out std_logic_vector(15 downto 0);	-- this channel's own registers; the store's are read in DMA63450
	regwdat	:in std_logic_vector(15 downto 0);
	regwr	:in std_logic_vector(1 downto 0);
	prot	:out std_logic;						-- a write to the address and count registers is refused

	-- the store's row as read: this channel's when the CPU addresses it
	s_mtc0	:in std_logic;		-- MTC=0
	s_btc0	:in std_logic;		-- BTC=0
	s_mar0	:in std_logic;		-- MAR(0)
	s_dar0	:in std_logic;		-- DAR(0)
	s_bar0	:in std_logic;		-- BAR(0)
	mtc_zero:in std_logic;		-- this channel's MTC is 0, whatever the store reads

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

	-- to the engine, while this channel is the one it serves
	o_state		:out dma_state_t;
	o_reqwait	:out std_logic;
	o_err		:out std_logic;		-- DMA_ERROR_EVT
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

	-- from the engine: what its sequence did with this channel, taken when busact and in its states
	e_state		:in dma_state_t;
	e_br_set	:in std_logic;
	e_br_clr	:in std_logic;
	e_rw_set	:in std_logic;
	e_bc_wr		:in std_logic;
	e_bc		:in integer range 0 to 3;
	e_ic		:in std_logic;		-- int_comp
	e_bs		:in std_logic;		-- S_BTCset
	e_cc		:in std_logic;		-- CCR_CNT_clr
	e_mb		:in std_logic;		-- MFC_BFC
	e_link_baerr:in std_logic;		-- LINK_BAERR of the engine's channel
	e_load_merr	:in std_logic;		-- LOAD_MERR of the engine's channel

	clk			:in std_logic;
	ce          :in std_logic := '1';
	is_ch3		:in std_logic;
	scsi_mode	:in std_logic := '0';
	rstn		:in std_logic;

	sabevt_out	:out std_logic := '0'
);
end dma63450_ch;

architecture rtl of dma63450_ch is
signal	S_COC	:std_logic;
signal	S_BTC	:std_logic;
signal	S_NDT	:std_logic;
signal	S_ERR	:std_logic;
signal	S_ACT	:std_logic;
signal	S_DIT	:std_logic;
signal	S_PCT	:std_logic;
signal	S_PCS	:std_logic;
signal	S_CER	:std_logic_vector(4 downto 0);

signal	S_COCset:std_logic;
signal	S_COCres:std_logic;
signal	S_BTCset:std_logic;
signal	SABevt:std_logic;
signal	STRpend:std_logic;
signal	S_BTCres:std_logic;
signal	S_NDTset:std_logic;
signal	S_NDTres:std_logic;
signal	S_ERRset:std_logic;
signal	S_ERRres:std_logic;
signal	S_DITset:std_logic;
signal	S_DITres:std_logic;
signal	S_PCTset:std_logic;
signal	S_PCTres:std_logic;
signal  PCLI_PREV :std_logic;
signal  PCL_LOW_COUNT :integer range 0 to 2;
signal  PCL_PULSE_CNT :integer range 0 to 4;

signal	DCR_XRM		:std_logic_vector(1 downto 0);
signal	DCR_DTYPE	:std_logic_vector(1 downto 0);
signal	DCR_DPS		:std_logic;
signal	DCR_PCL		:std_logic_vector(1 downto 0);
signal	OCR_DIR		:std_logic;
signal	OCR_BTD		:std_logic;
signal	OCR_SIZE	:std_logic_vector(1 downto 0);
signal	OCR_CHAIN	:std_logic_vector(1 downto 0);
signal	OCR_REQG	:std_logic_vector(1 downto 0);
signal	SCR_MAC		:std_logic_vector(1 downto 0);
signal	SCR_DAC		:std_logic_vector(1 downto 0);
signal	CCR_STR		:std_logic;
signal	CCR_CNT		:std_logic;
signal	CCR_HLT		:std_logic;
signal	CCR_SAB		:std_logic;
signal	CCR_INT		:std_logic;
signal	CPR_CP		:std_logic_vector(1 downto 0);
signal	NIV,EIV		:std_logic_vector(7 downto 0);
signal	MFC,DFC,BFC	:std_logic_vector(2 downto 0);
signal	MFC_BFC		:std_logic;
signal	GCR_BT		:std_logic_vector(1 downto 0);
signal	GCR_BR		:std_logic_vector(1 downto 0);

signal	bytecnt		:integer range 0 to 3;
signal	int_comp	:std_logic;
signal	CHactive	:std_logic;
signal	CONTMODE	:std_logic;
signal	reqwait	:std_logic;
signal	STATE	:dma_state_t;
signal	drqx	:std_logic;
signal	drqe	:std_logic;
signal	drqeclr:std_logic;
signal	CCR_CNT_clr:std_logic;

signal	TERR_SET	:std_logic;
signal	CERR_SET	:std_logic;
signal	MERR_EVT	:std_logic;
signal	TERR_CNT	:std_logic;
signal	CERR_CNT	:std_logic;
signal REGWR_ACTIVE :std_logic;
signal WR_EVT       :std_logic;
signal START_EVT      :std_logic;
signal CNT_EVT        :std_logic;
signal STR_ACCESS_ERR :std_logic;
signal PROT_WRITE_EVT :std_logic;
signal WRITE_REJECT   :std_logic;
signal PROTECTED_BLOCK:std_logic;
signal START_TERR     :std_logic;
signal START_MERR     :std_logic;
signal START_BERR     :std_logic;
signal START_BAERR    :std_logic;
signal LINK_BAERR     :std_logic;
signal START_MAERR    :std_logic;
signal START_DAERR    :std_logic;
signal LOAD_MERR      :std_logic;
signal START_CERR     :std_logic;
signal CNT_TERR       :std_logic;
signal CNT_CERR       :std_logic;
signal DMA_ERROR_EVT  :std_logic;
signal PCL_ABORT_EVT  :std_logic;
signal START_VALID    :std_logic;
signal DMA_ERROR_CODE :std_logic_vector(4 downto 0);
signal	eng		:std_logic;

component g_srff
port(
	set		:in std_logic;
	reset	:in std_logic;

	q		:out std_logic;

	clk		:in std_logic;
	ce      :in std_logic := '1';
	rstn	:in std_logic
);
end component;
begin

	WR_EVT<='1' when regwr/="00" and REGWR_ACTIVE='0' else '0';

	START_EVT<='1' when WR_EVT='1' and
	                    regaddr(5 downto 1)="00011" and
	                    regwr(0)='1' and regwdat(7)='1' else '0';

	CNT_EVT<='1' when WR_EVT='1' and
	                  regaddr(5 downto 1)="00011" and
	                  regwr(0)='1' and regwdat(6)='1' else '0';

	STR_ACCESS_ERR<='1' when START_EVT='1' and regwr(1)='1' else '0';

	PROT_WRITE_EVT<='1' when WR_EVT='1' and
	                         (CCR_STR='1' or CHactive='1') and
	                         ((regaddr(5 downto 1)="00010" and regwr/="00") or
	                          (regaddr(5 downto 1)="00011" and regwr(1)='1') or
	                          (regaddr(5 downto 1)="00101" and regwr/="00") or
	                          ((regaddr(5 downto 1)="00110" or
	                            regaddr(5 downto 1)="00111") and regwr/="00") or
	                          ((regaddr(5 downto 1)="01010" or
	                            regaddr(5 downto 1)="01011") and regwr/="00") or
	                          (regaddr(5 downto 1)="10100" and regwr(0)='1') or
	                          (regaddr(5 downto 1)="11000" and regwr(0)='1'))
	                else '0';

PROTECTED_BLOCK<=PROT_WRITE_EVT or WRITE_REJECT or STR_ACCESS_ERR;
prot<=PROTECTED_BLOCK;

START_TERR<='1' when START_EVT='1' and
                     (STR_ACCESS_ERR='1' or CHactive='1' or
                      S_COC='1' or S_BTC='1' or
                      S_NDT='1' or S_ERR='1') else '0';

START_MERR<='1' when START_EVT='1' and
                     OCR_CHAIN="00" and s_mtc0='1' else '0';

START_BERR<='1' when START_EVT='1' and
                     OCR_CHAIN="10" and s_btc0='1' else '0';

START_BAERR<='1' when START_EVT='1' and
                      OCR_CHAIN(1)='1' and s_bar0='1' else '0';

LINK_BAERR<=e_link_baerr and busact;

START_MAERR<='1' when START_EVT='1' and
                      (OCR_SIZE="01" or OCR_SIZE="10") and
                      s_mar0='1' else '0';

START_DAERR<='1' when START_EVT='1' and
                      DCR_DTYPE(1)='0' and DCR_DPS='1' and
                      (OCR_SIZE="01" or OCR_SIZE="10") and
                      s_dar0='1' else '0';

LOAD_MERR<=e_load_merr and busact;

START_CERR<='1' when START_EVT='1' and
                     (DCR_XRM="01" or SCR_MAC="11" or
                      SCR_DAC="11" or OCR_CHAIN="01" or
                      (DCR_DTYPE(1)='1' and
                       ((DCR_DPS='0' and OCR_SIZE/="00") or
                        (DCR_DPS='1' and OCR_SIZE/="01"))) or
                      (DCR_DTYPE(1)='0' and DCR_DPS='1' and
                       OCR_SIZE="00" and OCR_REQG(1)='1') or
                      (DCR_DTYPE(1)='0' and DCR_DPS='1' and
                       OCR_SIZE="11")) else '0';

CNT_TERR<='1' when CNT_EVT='1' and
                   ((CHactive='0' and START_EVT='0') or
                    (CHactive='1' and S_BTC='1')) else '0';

CNT_CERR<='1' when CNT_EVT='1' and
                   (CHactive='1' or START_EVT='1') and
                   OCR_CHAIN(1)='1' else '0';

DMA_ERROR_EVT<=START_TERR or PROT_WRITE_EVT or CNT_TERR or
               START_MERR or START_BERR or START_BAERR or LINK_BAERR or START_MAERR or
               START_DAERR or
               LOAD_MERR or
               START_CERR or CNT_CERR or PCL_ABORT_EVT;

PCL_ABORT_EVT<='1' when DCR_PCL="11" and
                         DCR_DTYPE(0)='0' and
                         S_PCT='1' and
                         (CCR_STR='1' or CHactive='1') else '0';

START_VALID<='1' when START_EVT='1' and DMA_ERROR_EVT='0' else '0';

DMA_ERROR_CODE<=
        "10000" when PCL_ABORT_EVT='1' else
        "00010" when START_TERR='1' or PROT_WRITE_EVT='1' or CNT_TERR='1' else
        "01101" when START_MERR='1' or LOAD_MERR='1' else
        "01111" when START_BERR='1' else
        "00111" when START_BAERR='1' or LINK_BAERR='1' else
        "00101" when START_MAERR='1' else
        "00110" when START_DAERR='1' else
        "00001" when START_CERR='1' or CNT_CERR='1' else
        "00000";

	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				REGWR_ACTIVE<='0';
				WRITE_REJECT<='0';
			elsif(ce='1')then
				if(regwr/="00")then
					REGWR_ACTIVE<='1';
					if(PROT_WRITE_EVT='1' or STR_ACCESS_ERR='1')then
						WRITE_REJECT<='1';
					end if;
				else
					REGWR_ACTIVE<='0';
					WRITE_REJECT<='0';
				end if;
			end if;
		end if;
	end process;

        pclo <= '0' when DCR_PCL="10" and PCL_PULSE_CNT>0 else '1';

        process(clk,rstn)begin
                if rising_edge(clk) then
                        if(rstn='0')then
                                PCL_PULSE_CNT<=0;
                        elsif(ce='1')then
                                if(START_VALID='1' and DCR_PCL="10" and
                                   DCR_DTYPE(0)='0')then
                                        PCL_PULSE_CNT<=4;
                                elsif(PCL_PULSE_CNT>0)then
                                        PCL_PULSE_CNT<=PCL_PULSE_CNT-1;
                                end if;
                        end if;
                end if;
        end process;

	S_NDTset <= donei;
	S_DITset <= '0';
        process(clk,rstn)begin
                if rising_edge(clk) then
                        if(rstn='0')then
                                PCLI_PREV<='0';
                                PCL_LOW_COUNT<=0;
                                S_PCTset<='0';
                        elsif(ce='1')then
                                S_PCTset<='0';

                                if(pcli='1')then
                                        PCL_LOW_COUNT<=0;
                                elsif(PCLI_PREV='1')then
                                        PCL_LOW_COUNT<=1;
                                elsif(PCL_LOW_COUNT=1)then
                                        PCL_LOW_COUNT<=2;
                                        S_PCTset<='1';
                                end if;

                                PCLI_PREV<=pcli;
                        end if;
                end if;
        end process;

	COCR	:g_srff port map(S_COCset,S_COCres,S_COC,clk,ce,rstn);
	BTCR	:g_srff port map(S_BTCset,S_BTCres,S_BTC,clk,ce,rstn);
	NDTR	:g_srff port map(S_NDTset,S_NDTres,S_NDT,clk,ce,rstn);
	ERRR	:g_srff port map(S_ERRset,S_ERRres,S_ERR,clk,ce,rstn);
	DITR	:g_srff port map(S_DITset,S_DITres,S_DIT,clk,ce,rstn);
	PCTR	:g_srff port map(S_PCTset,S_PCTres,S_PCT,clk,ce,rstn);

	S_BTCres<=regwdat(14) when regaddr(5 downto 1)="00000" and regwr(1)='1' else '0';
	SABevt<='1' when CCR_SAB='1' and CHactive='1' else '0';
	MERR_EVT<='1' when STATE=ST_IDLE and CHactive='1' and
	                     OCR_CHAIN="00" and mtc_zero='1' else '0';
	sabevt_out<=SABevt;
	S_COCset<=int_comp or SABevt or DMA_ERROR_EVT;

	S_COCres<=regwdat(15) when regaddr(5 downto 1)="00000" and regwr(1)='1' else '0';
	S_NDTres<=regwdat(13) when regaddr(5 downto 1)="00000" and regwr(1)='1' else '0';
	S_ERRres<=regwdat(12) when regaddr(5 downto 1)="00000" and regwr(1)='1' else '0';
	S_DITres<=regwdat(10) when regaddr(5 downto 1)="00000" and regwr(1)='1' else '0';
	S_PCTres<=regwdat( 9) when regaddr(5 downto 1)="00000" and regwr(1)='1' else '0';

	process(clk,rstn)
	variable ldrqx	:std_logic;
	begin
		if rising_edge(clk) then
			if(rstn='0')then
				drqx<='0';
				drqe<='0';
				ldrqx:='0';
			elsif(ce = '1')then
				drqx<=drq;
				if(drqx='1' and ldrqx='0')then
					drqe<='1';
				elsif(drqeclr='1')then
					drqe<='0';
				end if;
				ldrqx:=drqx;
			end if;
		end if;
	end process;

	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				DCR_XRM<=(others=>'0');
				DCR_DTYPE<=(others=>'0');
				DCR_DPS<='0';
				DCR_PCL<=(others=>'0');
				OCR_DIR<='0';
				OCR_BTD<='0';
				OCR_SIZE<=(others=>'0');
				OCR_CHAIN<=(others=>'0');
				OCR_REQG<=(others=>'0');
				SCR_MAC<=(others=>'0');
				SCR_DAC<=(others=>'0');
				CCR_STR<='0';
				CCR_CNT<='0';
				CCR_HLT<='0';
				CCR_SAB<='0';
				CCR_INT<='0';
				CPR_CP<=(others=>'0');
				NIV<=x"0F";
				EIV<=x"0F";
			elsif(ce = '1')then
				CCR_STR<='0';
				CCR_SAB<='0';
				case regaddr(5 downto 1) is
				when "00010" =>
					if(regwr(1)='1' and PROTECTED_BLOCK='0')then
						DCR_XRM<=regwdat(15 downto 14);
						DCR_DTYPE<=regwdat(13 downto 12);
						DCR_DPS<=regwdat(11);
						DCR_PCL<=regwdat(9 downto 8);
					end if;
					if(regwr(0)='1' and PROTECTED_BLOCK='0')then
						OCR_DIR<=regwdat(7);
						OCR_BTD<=regwdat(6);
						OCR_SIZE<=regwdat(5 downto 4);
						OCR_CHAIN<=regwdat(3 downto 2);
						OCR_REQG<=regwdat(1 downto 0);
					end if;
				when "00011" =>
					if(regwr(1)='1' and PROTECTED_BLOCK='0')then
						SCR_MAC<=regwdat(11 downto 10);
						SCR_DAC<=regwdat(9 downto 8);
					end if;
					if(regwr(0)='1')then
						CCR_STR<=START_VALID;
						if(regwdat(6)='1')then
							CCR_CNT<='1';
						end if;
						CCR_HLT<=regwdat(5);
						CCR_SAB<=regwdat(4);
						CCR_INT<=regwdat(3);
					end if;
				when "10010" =>
					if(regwr(0)='1')then
						NIV<=regwdat(7 downto 0);
					end if;
				when "10011" =>
					if(regwr(0)='1')then
						EIV<=regwdat(7 downto 0);
					end if;
				when "10110" =>
					if(regwr(0)='1')then
						CPR_CP<=regwdat(1 downto 0);
					end if;
				when others =>
				end case;
				if(CCR_CNT_clr='1' or CCR_SAB='1' or DMA_ERROR_EVT='1' or
				   MERR_EVT='1' or int_comp='1')then
					CCR_CNT<='0';
				end if;
			end if;
		end if;
	end process;

	-- MFC, DFC and BFC have no reset, as upstream's
	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				null;
			elsif(ce = '1')then
				if(regaddr(5 downto 1)="10100" and regwr(0)='1' and PROTECTED_BLOCK='0')then
					MFC<=regwdat(2 downto 0);
				elsif(MFC_BFC='1')then
					MFC<=BFC;
				end if;
				if(regaddr(5 downto 1)="11000" and regwr(0)='1' and PROTECTED_BLOCK='0')then
					DFC<=regwdat(2 downto 0);
				end if;
				if(regaddr(5 downto 1)="11100" and regwr(0)='1')then
					BFC<=regwdat(2 downto 0);
				end if;
			end if;
		end if;
	end process;

	S_PCS<=pcli;

	S_ACT<=CHactive;
	buschk<=reqwait when STATE=ST_BUSWAIT or STATE=ST_CHAINBUSWAIT else '0';

	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				GCR_BT <= (others => '0');
				GCR_BR <= (others => '0');
			elsif(ce = '1')then
				if(regaddr(5 downto 1)="11111" and (regwr(0)='1' or regwr(1)='1'))then
					GCR_BT <= regwdat(3 downto 2);
					GCR_BR <= regwdat(1 downto 0);
				end if;
			end if;
		end if;
	end process;

	regrdat<=
		S_COC & S_BTC & S_NDT & S_ERR & S_ACT & S_DIT & S_PCT & S_PCS & "000" & S_CER when regaddr(5 downto 1)="00000" else
		DCR_XRM & DCR_DTYPE & DCR_DPS & '0' & DCR_PCL & OCR_DIR & OCR_BTD & OCR_SIZE & OCR_CHAIN & OCR_REQG when regaddr(5 downto 1)="00010" else
		"0000" & SCR_MAC & SCR_DAC & '0' & CCR_CNT & CCR_HLT & '0' & CCR_INT & "000" when regaddr(5 downto 1)="00011" else
		x"00" & "00000" & MFC when regaddr(5 downto 1)="10100" else
		x"00" & "00000" & DFC when regaddr(5 downto 1)="11000" else
		x"00" & "00000" & BFC when regaddr(5 downto 1)="11100" else
		x"00" & NIV when regaddr(5 downto 1)="10010" else
		x"00" & EIV when regaddr(5 downto 1)="10011" else
		x"00" & "000000" & CPR_CP when regaddr(5 downto 1)="10110" else
		x"000" & GCR_BT & GCR_BR when regaddr(5 downto 1)="11111" else
		x"0000";

	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				CHactive<='0';
				STRpend<='0';
			elsif(ce = '1')then
				if(START_VALID='1')then
					CHactive<='1';
				elsif(DMA_ERROR_EVT='1' or MERR_EVT='1')then
					CHactive<='0';
				elsif(CCR_SAB='1')then
					CHactive<='0';
				elsif(int_comp='1')then
					CHactive<='0';
				end if;
				if(CCR_STR='1' and is_ch3='1' and STATE/=ST_IDLE)then
					STRpend<='1';
				elsif(STATE=ST_IDLE)then
					STRpend<='0';
				end if;
			end if;
		end if;
	end process;

	-- the engine's: busact (the arbiter picked this channel), no error, not waiting a cycle, and in a
	-- state that isn't idle or waiting for a request
	eng<='1' when busact='1' and DMA_ERROR_EVT='0' and reqwait='0' and
	              STATE/=ST_IDLE and STATE/=ST_RQWAIT else '0';

	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				STATE<=ST_IDLE;
				busreq<='0';
				bytecnt<=0;
				CCR_CNT_clr<='0';
				int_comp<='0';
				S_BTCset<='0';
				MFC_BFC<='0';
				CONTMODE<='0';
				reqwait<='0';
				drqeclr<='0';
			elsif(ce = '1')then
				CCR_CNT_clr<='0';
				int_comp<='0';
				S_BTCset<='0';
				MFC_BFC<='0';
				drqeclr<='0';
				if(DMA_ERROR_EVT='1')then
					busreq<='0';
					STATE<=ST_IDLE;
					reqwait<='0';
					drqeclr<='1';
				elsif(reqwait='1')then
					reqwait<='0';
				elsif(eng='1')then
					STATE<=e_state;
					if(e_br_set='1')then
						busreq<='1';
					elsif(e_br_clr='1')then
						busreq<='0';
					end if;
					if(e_rw_set='1')then
						reqwait<='1';
					end if;
					if(e_bc_wr='1')then
						bytecnt<=e_bc;
					end if;
					int_comp<=e_ic;
					S_BTCset<=e_bs;
					CCR_CNT_clr<=e_cc;
					MFC_BFC<=e_mb;
				else
					case STATE is
					when ST_IDLE =>
						if(CHactive='1')then
							if(MERR_EVT='1')then
								busreq<='0';
								STATE<=ST_IDLE;
							elsif(is_ch3='0') then
								drqeclr<='1';
							end if;
							if(MERR_EVT='0')then
								CONTMODE<='0';
								if(OCR_CHAIN(1)='1')then
									busreq<='1';
									STATE<=ST_CHAINBUSWAIT;
									reqwait<='1';
								else
									state<=st_RQWAIT;
									if(scsi_mode='1')then
										reqwait<='1';
									end if;
								end if;
							end if;
						end if;
					when ST_RQWAIT =>
						if(CHactive='0' or STRpend='1' or
						   (CCR_STR='1' and is_ch3='1' and CHactive='1'))then
							STATE<=ST_IDLE;
							if(STRpend='1' or
							   (CCR_STR='1' and is_ch3='1' and CHactive='1'))then
								drqeclr<='1';
							end if;
						elsif(CCR_HLT='1')then
							busreq<='0';
						else
							case OCR_REQG is
							when "00" | "01" =>
								busreq<='1';
								bytecnt<=0;
								STATE<=ST_BUSWAIT;
								reqwait<='1';
							when "10" =>
								case DCR_XRM is
								when "10" | "11"=>
									if(drqe='1' and drqx='1')then
										busreq<='1';
										bytecnt<=0;
										STATE<=ST_BUSWAIT;
										reqwait<='1';
										drqeclr<='1';
									end if;
								when others =>
									if(drqx='1')then
										busreq<='1';
										bytecnt<=0;
										STATE<=ST_BUSWAIT;
										reqwait<='1';
										drqeclr<='1';
									end if;
								end case;
							when "11" =>
								case DCR_XRM is
								when "10" | "11" =>
									if((drqe='1' and drqx='1') or CONTMODE='0')then
										busreq<='1';
										CONTMODE<='1';
										STATE<=ST_BUSWAIT;
										reqwait<='1';
										drqeclr<='1';
									end if;
								when others =>
									if(drqx='1' or CONTMODE='0')then
										busreq<='1';
										CONTMODE<='1';
										STATE<=ST_BUSWAIT;
										reqwait<='1';
										drqeclr<='1';
									end if;
								end case;
							when others =>
								STATE<=ST_IDLE;
							end case;
						end if;
					-- waiting for the bus, not yet given it (given it, it is the engine's)
					when ST_BUSWAIT =>
						busreq<='1';
					when ST_CHAINBUSWAIT =>
						if(CHactive='1')then
							busreq<='1';
						else
							busreq<='0';
							STATE<=ST_IDLE;
						end if;
					when others =>
						STATE<=ST_IDLE;
					end case;
				end if;
			end if;
		end if;
	end process;

	process(clk,rstn)
	variable lCNT	:std_logic;
	begin
		if rising_edge(clk) then
			if(rstn='0')then
				TERR_CNT<='0';
				CERR_CNT<='0';
				lCNT:='0';
			elsif(ce = '1')then
				TERR_CNT<='0';
				CERR_CNT<='0';
				if(lCNT='0' and CCR_CNT='1')then
					if(OCR_CHAIN(1)='1' and S_ACT='0')then
						TERR_CNT<='1';
					elsif(OCR_CHAIN(1)='1')then
						CERR_CNT<='1';
					end if;
				end if;
				lCNT:=CCR_CNT;
			end if;
		end if;
	end process;

	CERR_SET<=CERR_CNT;
	TERR_SET<=TERR_CNT;

	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				S_ERRset<='0';
				S_CER<=(others=>'0');
			elsif(ce = '1')then
				S_ERRset<='0';
				if(S_ERRres='1')then
					S_CER<=(others=>'0');
				elsif(S_ERR='0')then
					if(DMA_ERROR_EVT='1')then
						S_CER<=DMA_ERROR_CODE;
						S_ERRset<='1';
					elsif(MERR_EVT='1')then
						S_CER<="01101";
						S_ERRset<='1';
					elsif(SABevt='1')then
						S_CER<="10001";
						S_ERRset<='1';
					elsif(CERR_SET='1')then
						S_CER<="00001";
						S_ERRset<='1';
					elsif(TERR_SET='1')then
						S_CER<="00010";
						S_ERRset<='1';
					elsif(int_comp='1')then
						S_CER<="00000";
					end if;
				end if;
			end if;
		end if;
	end process;

        irq<='1' when CCR_INT='1' and
                     (S_ERR='1' or S_COC='1' or S_BTC='1' or S_NDT='1' or
                      (S_PCT='1' and DCR_PCL="01")) else '0';
        ivect<=EIV when S_ERR='1' else NIV;

	reqg<='1' when OCR_REQG="00" else '0';
	pri<=CPR_CP;
	doneo<=int_comp;
	bt<=GCR_BT;
	br<=GCR_BR;

	o_state<=STATE;
	o_reqwait<=reqwait;
	o_err<=DMA_ERROR_EVT;
	o_chactive<=CHactive;
	o_bytecnt<=bytecnt;
	o_drqx<=drqx;
	o_xrm<=DCR_XRM;
	o_dtype<=DCR_DTYPE;
	o_dps<=DCR_DPS;
	o_dir<=OCR_DIR;
	o_size<=OCR_SIZE;
	o_chain<=OCR_CHAIN;
	o_reqgs<=OCR_REQG;
	o_mac<=SCR_MAC;
	o_dac<=SCR_DAC;
	o_cnt<=CCR_CNT;
	o_hlt<=CCR_HLT;

end rtl;
