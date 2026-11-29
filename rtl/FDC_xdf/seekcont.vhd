LIBRARY	IEEE;
USE	IEEE.STD_LOGIC_1164.ALL;
USE IEEE.STD_LOGIC_ARITH.ALL;
USE	IEEE.STD_LOGIC_UNSIGNED.ALL;

entity seekcont is
generic(
	maxtrack	:integer	:=80
);
port(
	uselin	:in std_logic_vector(1 downto 0);
	inireq	:in std_logic;
	seekreq	:in std_logic;
	destin	:in integer range 0 to maxtrack;
	tdi		:in std_logic_vector(3 downto 0);
	
	iniout	:out std_logic_vector(3 downto 0);
	seekout	:out std_logic_vector(3 downto 0);
	dest0	:out integer range 0 to maxtrack;
	dest1	:out integer range 0 to maxtrack;
	dest2	:out integer range 0 to maxtrack;
	dest3	:out integer range 0 to maxtrack;
	tdo	:out std_logic_vector(3 downto 0);
	readyin	:in std_logic;
	
	sendin	:in std_logic_vector(3 downto 0);
	serrin	:in std_logic_vector(3 downto 0);
	sbusyin	:in std_logic_vector(3 downto 0);
	
	seek_end	:out std_logic_vector(3 downto 0);
	seek_err	:out std_logic_vector(3 downto 0);
	readyout	:out std_logic;
	
	seek_pend	:out std_logic_vector(3 downto 0);
	busy	:out std_logic;
	uselout	:out std_logic_vector(1 downto 0);
	
	ss_frz	:in std_logic := '0';	-- a save state's freeze: every clocked process stands still
	-- a save state's chain, while frozen: the requests, the drive under way, the destinations and the
	-- pulses out (84 bits from ss_si to ss_so)
	ss_sh	:in std_logic := '0';
	ss_si	:in std_logic := '0';
	ss_so	:out std_logic;
	clk		:in std_logic;
	rstn	:in	std_logic
);
end seekcont;

architecture rtl of seekcont is
signal	inipend	:std_logic_vector(3 downto 0);
signal	seekpend:std_logic_vector(3 downto 0);
signal	curunit	:integer range 0 to 7;			-- power-of-two ranges: a save state's chain passes through them
signal	destb0	:integer range 0 to 127;
signal	destb1	:integer range 0 to 127;
signal	destb2	:integer range 0 to 127;
signal	destb3	:integer range 0 to 127;
signal	dest0_r,dest1_r,dest2_r,dest3_r	:integer range 0 to 127;
signal	readyout_r	:std_logic;
signal	iniout_r,seekout_r,seek_end_r,seek_err_r	:std_logic_vector(3 downto 0);

begin

	process(clk,rstn)
	variable tmp	:std_logic;
	variable	sel	:integer range 0 to 4;
	variable ssc	:std_logic_vector(83 downto 0);
	begin
		if(rstn='0')then
			destb0<=0;
			destb1<=0;
			destb2<=0;
			destb3<=0;
			dest0_r<=0;
			dest1_r<=0;
			dest2_r<=0;
			dest3_r<=0;
			inipend<=(others=>'0');
			seekpend<=(others=>'0');
			curunit<=4;
			readyout_r<='0';
			tdo<=(others=>'0');
		elsif(clk' event and clk='1')then
			if(ss_sh='1')then
				ssc:=inipend & seekpend & conv_std_logic_vector(curunit,3) & conv_std_logic_vector(destb0,7) & conv_std_logic_vector(destb1,7) & conv_std_logic_vector(destb2,7) & conv_std_logic_vector(destb3,7) & conv_std_logic_vector(dest0_r,7) & conv_std_logic_vector(dest1_r,7) & conv_std_logic_vector(dest2_r,7) & conv_std_logic_vector(dest3_r,7) & readyout_r & iniout_r & seekout_r & seek_end_r & seek_err_r;
				ssc:=ssc(82 downto 0) & ss_si;
				inipend<=ssc(83 downto 80);
				seekpend<=ssc(79 downto 76);
				curunit<=conv_integer(ssc(75 downto 73));
				destb0<=conv_integer(ssc(72 downto 66));
				destb1<=conv_integer(ssc(65 downto 59));
				destb2<=conv_integer(ssc(58 downto 52));
				destb3<=conv_integer(ssc(51 downto 45));
				dest0_r<=conv_integer(ssc(44 downto 38));
				dest1_r<=conv_integer(ssc(37 downto 31));
				dest2_r<=conv_integer(ssc(30 downto 24));
				dest3_r<=conv_integer(ssc(23 downto 17));
				readyout_r<=ssc(16);
				iniout_r<=ssc(15 downto 12);
				seekout_r<=ssc(11 downto 8);
				seek_end_r<=ssc(7 downto 4);
				seek_err_r<=ssc(3 downto 0);
			elsif(ss_frz='0')then	-- the freeze
			iniout_r<=(others=>'0');
			seekout_r<=(others=>'0');
			seek_end_r<=(others=>'0');
			seek_err_r<=(others=>'0');
			if(inireq='1' or seekreq='1')then
				case uselin is
				when "00" =>
					inipend(0)<=inireq;
					seekpend(0)<=seekreq;
					destb0<=destin;
					tdo(0)<=tdi(0);
				when "01" =>
					inipend(1)<=inireq;
					seekpend(1)<=seekreq;
					destb1<=destin;
					tdo(1)<=tdi(1);
				when "10" =>
					inipend(2)<=inireq;
					seekpend(2)<=seekreq;
					destb2<=destin;
					tdo(2)<=tdi(2);
				when "11" =>
					inipend(3)<=inireq;
					seekpend(3)<=seekreq;
					destb3<=destin;
					tdo(3)<=tdi(3);
				end case;
			end if;
			
			if(curunit<4)then
				if(sendin(curunit)='1')then
					if(seekpend(curunit)='0' and inipend(curunit)='0')then
						seek_end_r(curunit)<='1';
					end if;
					curunit<=4;
					readyout_r<=readyin;
				elsif(serrin(curunit)='1')then
					seek_err_r(curunit)<='1';
					curunit<=4;
					readyout_r<=readyin;
--				elsif(sbusyin(curunit)='0')then
--					seek_end_r(curunit)<='1';
--					curunit<=4;
--					readyout_r<=readyin;
				end if;
			else
				sel:=4;
				for i in 3 downto 0 loop
					if(inipend(i)='1' or seekpend(i)='1')then
						sel:=i;
					end if;
				end loop;
				if(sel/=4)then
					curunit<=sel;
					iniout_r(sel)<=inipend(sel);
					seekout_r(sel)<=seekpend(sel);
					inipend(sel)<='0';
					seekpend(sel)<='0';
					case sel is
					when 0 =>
						dest0_r<=destb0;
					when 1 =>
						dest1_r<=destb1;
					when 2 =>
						dest2_r<=destb2;
					when 3 =>
						dest3_r<=destb3;
					when others =>
					end case;
				end if;
			end if;
			end if;
		end if;
	end process;
	
	busy<=	'1' when inipend/="0000" else
				'1' when seekpend/="0000" else
				'0' when curunit=4 else
				'1';
				
	uselout<=	"00" when curunit=0 else
					"01" when curunit=1 else
					"10" when curunit=2 else
					"11" when curunit=3 else
					"00";
	
	seek_pend<=inipend or seekpend;
	dest0<=dest0_r;
	dest1<=dest1_r;
	dest2<=dest2_r;
	dest3<=dest3_r;
	readyout<=readyout_r;
	iniout<=iniout_r;
	seekout<=seekout_r;
	seek_end<=seek_end_r;
	seek_err<=seek_err_r;
	ss_so<=inipend(3);
	
end rtl;

