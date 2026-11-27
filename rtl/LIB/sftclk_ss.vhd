-- SPDX-License-Identifier: GPL-3.0-or-later
-- SFTCLK with a save state's chain through it: the keyboard controller's 5 us tick. The count is held
-- as bits so that a pattern shifted through it stays a number the count can reach again.
library ieee;
use ieee.std_logic_1164.all;
use IEEE.std_logic_unsigned.all;
use IEEE.std_logic_arith.all;

entity sftclk_ss is
generic(
	SYS_CLK	:integer	:=20000;
	OUT_CLK	:integer	:=1600;
	selWIDTH :integer	:=2;
	cbits	:integer	:=5		-- the count's width: 2**cbits >= SYS_CLK/OUT_CLK
);
port(
	sel		:in std_logic_vector(selWIDTH-1 downto 0);
	SFT		:out std_logic;

	clk		:in std_logic;
	ce      :in std_logic := '1';
	rstn	:in std_logic;
	-- the chain, while frozen: ss_si into the count's bottom, then the select count, SFT out
	ss_sh	:in std_logic := '0';
	ss_si	:in std_logic := '0';
	ss_so	:out std_logic
);
end sftclk_ss;

architecture main of sftclk_ss is
constant count	:integer	:=SYS_CLK/OUT_CLK;
signal	counter	:std_logic_vector(cbits-1 downto 0);
signal	selcounter :std_logic_vector(selWIDTH-1 downto 0);
signal	SFT_i	:std_logic;
constant selallzero	:std_logic_vector(selWIDTH-1 downto 0)	:=(others=>'0');
begin
	process(clk,rstn)
	variable c	:std_logic_vector(cbits+selWIDTH downto 0);
	begin
		if rising_edge(clk) then
			if(rstn='0')then
				counter<=conv_std_logic_vector(count-1,cbits);
				SFT_i<='0';
				selcounter<=(others=>'0');
			elsif(ss_sh='1')then
				c:=SFT_i & selcounter & counter;
				c:=c(cbits+selWIDTH-1 downto 0) & ss_si;
				SFT_i<=c(cbits+selWIDTH);
				selcounter<=c(cbits+selWIDTH-1 downto cbits);
				counter<=c(cbits-1 downto 0);
			elsif(ce = '1')then
				if(counter=0)then
					if(selcounter=selallzero)then
						selcounter<=sel;
						SFT_i<='1';
					else
						selcounter<=selcounter-1;
						SFT_i<='0';
					end if;
					counter<=conv_std_logic_vector(count-1,cbits);
				else
					SFT_i<='0';
					counter<=counter-1;
				end if;
			end if;
		end if;
	end process;
	SFT<=SFT_i;
	ss_so<=SFT_i;
end main;
