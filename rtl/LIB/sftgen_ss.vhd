-- SPDX-License-Identifier: GPL-3.0-or-later
-- sftgen with a save state's chain through it: the MFP's timer prescalers. The count is held as an
-- integer of a power-of-two range so that a pattern shifted through it stays in range.
library IEEE,work;
use IEEE.std_logic_1164.all;
use	IEEE.std_logic_unsigned.all;
use	IEEE.std_logic_arith.all;

entity sftgen_ss is
generic(
	maxlen	:integer	:=100;
	cbits	:integer	:=7		-- the count's width: 2**cbits > maxlen
);
port(
	len		:in integer range 0 to maxlen;
	sft		:out std_logic;

	clk		:in std_logic;
	ce      :in std_logic := '1';
	rstn	:in std_logic;
	-- the chain, while frozen: ss_si into the count's bottom, its top into sft, sft out
	ss_sh	:in std_logic := '0';
	ss_si	:in std_logic := '0';
	ss_so	:out std_logic
);
end sftgen_ss;
architecture rtl of sftgen_ss is
signal	count	:integer range 0 to 2**cbits-1;
signal	sft_i	:std_logic;
begin
	process(clk,rstn)
	variable c	:std_logic_vector(cbits-1 downto 0);
	begin
		if rising_edge(clk) then
			if(rstn='0')then
				count<=0;
				sft_i<='0';
			elsif(ss_sh='1')then
				c:=conv_std_logic_vector(count,cbits);
				sft_i<=c(cbits-1);
				count<=conv_integer(c(cbits-2 downto 0) & ss_si);
			elsif(ce = '1')then
				if(count>1)then
					count<=count-1;
					sft_i<='0';
				else
					sft_i<='1';
					count<=len;
				end if;
			end if;
		end if;
	end process;
	sft<=sft_i;
	ss_so<=sft_i;
end rtl;
