LIBRARY	IEEE;
USE	IEEE.STD_LOGIC_1164.ALL;
USE	IEEE.STD_LOGIC_ARITH.ALL;
USE	IEEE.STD_LOGIC_UNSIGNED.ALL;

entity heademu is
generic(
	maxtrack	:integer	:=79;
	maxset		:integer	:=10;
	initseek	:integer	:=0
);
port(
	desttrack	:in integer range 0 to maxtrack;
	destset		:in std_logic;
	setwait		:in integer range 0 to maxset;		--settling time
	
	curtrack	:out integer range 0 to maxtrack;
	
	reachtrack	:out std_logic;
	busy		:out std_logic;
	
	track0n		:out std_logic;
	
	init		:in std_logic;
	seekerr		:out std_logic;
	
	sft			:in std_logic;
	ss_frz	:in std_logic := '0';	-- a save state's freeze: every clocked process stands still
	-- a save state's chain, while frozen: the head's position, its move and its wait (24 bits from ss_si to
	-- ss_so); ss_cap takes the two states' images, ss_com puts them back
	ss_sh	:in std_logic := '0';
	ss_cap	:in std_logic := '0';
	ss_com	:in std_logic := '0';
	ss_si	:in std_logic := '0';
	ss_so	:out std_logic;
	clk			:in std_logic;
	rstn		:in std_logic
);
end heademu;

architecture rtl of heademu is
signal	current	:integer range 0 to 127;	-- a power of two's range: a save state's chain passes through it

	type state_t is (
		ST_INIIN0,
		ST_INIIN1,
		ST_INIOUT,
		ST_IDLE,
		ST_CONTROL,
		ST_WAITSET,
		ST_NOP
	);
	signal	state	:state_t;
	
	type movestate_t is(
		MS_IDLE,
		MS_SETDIR,
		MS_DIRWAIT,
		MS_SEEKON,
		MS_SEEKOFF,
		MS_SEEKWAIT
	);
	signal	movestate	:movestate_t;
	

signal	movedir		:std_logic;
signal	move		:std_logic;
signal	intbusy		:std_logic;
signal	curdir		:std_logic;
signal	wsetcount	:integer range 0 to 31;	-- likewise (maxset 30)
signal	reach_i		:std_logic;
signal	busy_i		:std_logic;
signal	ss_st		:std_logic_vector(2 downto 0);	-- the states' images
signal	ss_ms		:std_logic_vector(2 downto 0);
signal	ss_c1		:std_logic;
signal	seekerrb	:std_logic;
signal	track0s		:std_logic;
begin
	
	track0s<='0' when current=0 else '1';
	track0n<=track0s;
	
	process(clk,rstn)
	variable ssc	:std_logic_vector(19 downto 0);
	begin
		if(rstn='0')then
			current<=0;
			movedir<='1';
			move<='0';
			reach_i<='0';
			seekerrb<='0';
			if(initseek=0)then
				busy_i<='0';
				state<=ST_IDLE;
			else
				busy_i<='1';
				state<=ST_INIIN0;
			end if;
		elsif(clk' event and clk='1')then
			if(ss_cap='1')then
				ss_st<=conv_std_logic_vector(state_t'pos(state),3);
			elsif(ss_sh='1')then
				ssc:=ss_st & conv_std_logic_vector(current,7) & movedir & move & reach_i & busy_i & seekerrb & conv_std_logic_vector(wsetcount,5);
				ssc:=ssc(18 downto 0) & ss_si;
				ss_st<=ssc(19 downto 17);
				current<=conv_integer(ssc(16 downto 10));
				movedir<=ssc(9);
				move<=ssc(8);
				reach_i<=ssc(7);
				busy_i<=ssc(6);
				seekerrb<=ssc(5);
				wsetcount<=conv_integer(ssc(4 downto 0));
			elsif(ss_com='1')then
				state<=state_t'val(conv_integer(ss_st));
			elsif(ss_frz='0')then	-- the freeze
			reach_i<='0';
			move<='0';
			if(init='1')then
				STATE<=ST_INIIN0;
				current<=0;
				seekerrb<='0';
				busy_i<='1';
			end if;
			case state is
			when ST_INIIN0 =>
				if(intbusy='0')then
					if(track0s='0')then
						if(current<maxtrack)then
							movedir<='0';
							move<='1';
							current<=current+1;
						else
							seekerrb<='1';
							busy_i<='0';
							state<=ST_IDLE;
						end if;
					else
						current<=0;
						state<=st_INIIN1;
					end if;
				end if;
			when ST_INIIN1 =>
				if(intbusy='0')then
					if(current<1)then
						movedir<='0';
						move<='1';
						current<=current+1;
					else
						current<=maxtrack;
						state<=st_INIOUT;
					end if;
				end if;
			when ST_INIOUT =>
				if(intbusy='0')then
					if(track0s='1')then
						if(current>0)then
							current<=current-1;
							movedir<='1';
							move<='1';
						else
							seekerrb<='1';
							busy_i<='0';
							state<=ST_IDLE;
						end if;
					else
						current<=0;
						seekerrb<='0';
						wsetcount<=setwait;
						state<=ST_WAITSET;
					end if;
				end if;
			when ST_IDLE =>
				if(destset='1')then
					if(current=desttrack)then
						reach_i<='1';
						state<=ST_NOP;
						busy_i<='1';
					else
						if(desttrack>current)then
							movedir<='0';
						else
							movedir<='1';
						end if;
						state<=ST_CONTROL;
						busy_i<='1';
					end if;
				end if;
			when ST_NOP =>
				busy_i<='0';
				state<=st_IDLE;
			when ST_CONTROL =>
				if(intbusy='0')then
					if(current=desttrack)then
						wsetcount<=setwait;
						state<=ST_WAITSET;
					else
						move<='1';
						if(movedir='1')then
							current<=current-1;
						else
							current<=current+1;
						end if;
					end if;
				end if;
			when ST_WAITSET =>
				if(sft='1')then
					if(wsetcount>0)then
						wsetcount<=wsetcount-1;
					else
						reach_i<='1';
						busy_i<='0';
						state<=ST_IDLE;
					end if;
				end if;
			when others=>
				state<=ST_IDLE;
			end case;
			end if;
		end if;
	end process;
	
	process(clk,rstn)
	variable ssc	:std_logic_vector(3 downto 0);
	begin
		if(rstn='0')then
			curdir<='0';
			movestate<=MS_IDLE;
		elsif(clk' event and clk='1')then
			if(ss_cap='1')then
				ss_ms<=conv_std_logic_vector(movestate_t'pos(movestate),3);
			elsif(ss_sh='1')then
				ssc:=ss_ms & curdir;
				ssc:=ssc(2 downto 0) & ss_c1;
				ss_ms<=ssc(3 downto 1);
				curdir<=ssc(0);
			elsif(ss_com='1')then
				movestate<=movestate_t'val(conv_integer(ss_ms));
			elsif(ss_frz='0')then	-- the freeze
			if(move='1')then
				if(curdir=movedir)then
					movestate<=MS_SEEKON;
				else
					movestate<=MS_SETDIR;
				end if;
			elsif(sft='1')then
				case movestate is
				when MS_SETDIR =>
					curdir<=movedir;
					movestate<=MS_DIRWAIT;
				when MS_DIRWAIT =>
					movestate<=MS_SEEKON;
				when MS_SEEKON =>
					movestate<=MS_SEEKOFF;
				when MS_SEEKOFF =>
					movestate<=MS_SEEKWAIT;
				when MS_SEEKWAIT =>
					movestate<=MS_IDLE;
				when others =>
					movestate<=MS_IDLE;
				end case;
			end if;
			end if;
		end if;
	end process;
	
	intbusy<=	'1' when move='1' else
				'1' when movestate/=MS_IDLE else
				'0';

	curtrack<=current;
	reachtrack<=reach_i;
	busy<=busy_i;
	-- the chain: ss_si into the first process, its first bit out into the second's, ss_so out of that
	ss_c1<=ss_st(2);
	ss_so<=ss_ms(2);
	seekerr<=seekerrb and not (destset or init);


	
end rtl;
				
			
		
		


