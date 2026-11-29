library ieee;
use ieee.std_logic_1164.all;
use ieee.std_logic_unsigned.all;

entity MFPtimerS is
generic(
	SCFREQ		:integer	:=20000;		--kHz
	SS_PULSE	:integer	:=2			-- what the chain carries of the pulse mode: 0 nothing (no TI, no
										-- pulse mode), 1 its last mode (no TI), 2 the TI edge and its state too
);
port(
	mode	:in std_logic_vector(3 downto 0);
	wdat	:in std_logic_vector(7 downto 0);
	rdat	:out std_logic_vector(7 downto 0);
	wr		:in std_logic;
	TI		:in std_logic;
	INT		:out std_logic;
	
	clk		:in std_logic;
	ce      :in std_logic := '1';
	rstn	:in std_logic;
	-- a save state's chain while frozen (rtl/state/x68k_state.sv, the parts' ports): ss_si into the prescaler, then the
	-- TI edge, the pulse mode's last value, the counter, the state and INT, which is ss_so; crstn resets
	-- what the chain carries alone (the simulation's part reset; '1' in a build)
	ss_sh	:in std_logic := '0';
	ss_si	:in std_logic := '0';
	ss_so	:out std_logic;
	crstn	:in std_logic := '1'
);
end MFPtimerS;

architecture rtl of MFPtimerS is
constant MAXpres	:integer	:=SCFREQ*200/4000;
signal	prescale:integer range 0 to MAXpres;
signal	counter	:std_logic_vector(7 downto 0);
signal	rvalue	:std_logic_vector(7 downto 0);
signal	lTI,sTI		:std_logic;
signal	sft			:std_logic;
signal	psclk		:std_logic;
signal	redge,fedge	:std_logic;
signal	state		:std_logic;
signal	pmode,lpmode:std_logic;
signal	pmbgn		:std_logic;
signal	INT_i		:std_logic;
signal	c_pre,c_ti,c_pm	:std_logic;		-- the chain between the processes
signal	rstc		:std_logic;

component sftgen_ss
generic(
	maxlen	:integer	:=100;
	cbits	:integer	:=7
);
port(
	len		:in integer range 0 to maxlen;
	sft		:out std_logic;

	clk		:in std_logic;
	ce      :in std_logic := '1';
	rstn	:in std_logic;
	ss_sh	:in std_logic := '0';
	ss_si	:in std_logic := '0';
	ss_so	:out std_logic
);
end component;

function bitsfor(n :integer) return integer is
variable b :integer;
begin
	b:=1;
	while 2**b <= n loop b:=b+1; end loop;
	return b;
end function;
			
begin
	prescale<=
		SCFREQ*200/4000 when mode(2 downto 0)="111" else
		SCFREQ*100/4000 when mode(2 downto 0)="110" else
		SCFREQ* 64/4000 when mode(2 downto 0)="101" else
		SCFREQ* 50/4000 when mode(2 downto 0)="100" else
		SCFREQ* 16/4000 when mode(2 downto 0)="011" else
		SCFREQ* 10/4000 when mode(2 downto 0)="010" else
		SCFREQ*  4/4000 when mode(2 downto 0)="001" else
		0;

	rstc<=rstn and crstn;
	prescaler:sftgen_ss generic map(MAXpres,bitsfor(MAXpres))port map(prescale,psclk,clk,ce,rstc,ss_sh,ss_si,c_pre);
	
	process(clk,rstn)
	variable ss_v	:std_logic_vector(2 downto 0);
	begin
		if rising_edge(clk) then
			if(rstc='0')then
				lTI<='0';
				sTI<='0';
			elsif(ss_sh='1')then
				if(SS_PULSE=2)then
					ss_v:=lTI & sTI & c_pre;
					lTI<=ss_v(1);
					sTI<=ss_v(0);
				end if;
			elsif(ce = '1')then
				sTI<=TI;
				lTI<=sTI;
			end if;
		end if;
	end process;
	redge<='1' when sTI='1' and lTI='0' else '0';
	fedge<='1' when sTI='0' and lTI='1' else '0';
	
	sft<=psclk when mode(2 downto 0)/="000" else redge when mode(3)='1' else '0';
	
	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstn='0')then
				rvalue<=(others=>'0');
			elsif(ce = '1')then
				if(wr='1')then
					rvalue<=wdat;
				end if;
			end if;
		end if;
	end process;
	
	c_ti<=lTI when SS_PULSE=2 else c_pre;

	pmode<='1'  when mode(3)='1' and mode(2 downto 0)/="000" else '0';
	process(clk,rstn)begin
		if rising_edge(clk) then
			if(rstc='0')then
				lpmode<='0';
			elsif(ss_sh='1')then
				if(SS_PULSE>=1)then
					lpmode<=c_ti;
				end if;
			elsif(ce = '1')then
				lpmode<=pmode;
			end if;
		end if;
	end process;
	pmbgn<='1' when pmode='1' and lpmode='0' else '0';
	c_pm<=lpmode when SS_PULSE>=1 else c_ti;
	
	process(clk,rstn)
	variable ss_v	:std_logic_vector(9 downto 0);
	begin
		if rising_edge(clk) then
			if(rstc='0')then
				counter<=(others=>'0');
				state<='0';
				INT_i<='0';
			elsif(ss_sh='1')then
				if(SS_PULSE=2)then
					ss_v:=INT_i & state & counter;
					INT_i<=ss_v(8);
					state<=ss_v(7);
					counter<=ss_v(6 downto 0) & c_pm;
				else
					ss_v:='0' & INT_i & counter;
					INT_i<=ss_v(7);
					counter<=ss_v(6 downto 0) & c_pm;
				end if;
			elsif(ce = '1')then
				INT_i<='0';
				if(pmbgn='1')then
					counter<=rvalue;
					state<='0';
				end if;
				if(wr='1')then
					counter<=wdat;
				elsif(mode/="0000")then
					if(pmode='1')then
						if(state='0')then
							if(redge='1')then
								state<='1';
								counter<=rvalue;
							end if;
						else
							if(fedge='1')then
								state<='0';
								INT_i<='1';
							end if;
						end if;
					end if;
					if(sft='1')then
						if(pmode='1' and state='0')then
						else
							if(counter=x"01")then
								INT_i<='1';
	--							counter<=counter-x"01";
	--						elsif(counter=x"00")then
								counter<=rvalue;
							else
								counter<=counter-x"01";
							end if;
						end if;
					end if;
				end if;
			end if;
		end if;
	end process;
	
	rdat<=counter;
	INT<=INT_i;
	ss_so<=INT_i;
end rtl;

			
