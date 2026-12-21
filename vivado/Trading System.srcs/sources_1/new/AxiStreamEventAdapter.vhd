library IEEE;
use IEEE.STD_LOGIC_1164.ALL;

-- Combines the two 64-bit MM2S beats of each 128-bit DDR event.
-- The DDR layout is little-word-first: first beat -> event[63:0].
entity AxiStreamEventAdapter is
    port (
        clk           : in  std_logic;
        rst           : in  std_logic;
        s_axis_tdata  : in  std_logic_vector(63 downto 0);
        s_axis_tvalid : in  std_logic;
        s_axis_tready : out std_logic;
        parser_event  : out std_logic_vector(127 downto 0);
        parser_valid  : out std_logic;
        parser_ready  : in  std_logic
    );
end AxiStreamEventAdapter;

architecture RTL of AxiStreamEventAdapter is
    signal low_word       : std_logic_vector(63 downto 0) := (others => '0');
    signal event_reg      : std_logic_vector(127 downto 0) := (others => '0');
    signal have_low_word  : std_logic := '0';
    signal event_valid_reg: std_logic := '0';
begin
    parser_event <= event_reg;
    parser_valid <= event_valid_reg;
    s_axis_tready <= not event_valid_reg;

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                low_word <= (others => '0');
                event_reg <= (others => '0');
                have_low_word <= '0';
                event_valid_reg <= '0';
            else
                if event_valid_reg = '1' and parser_ready = '1' then
                    event_valid_reg <= '0';
                end if;

                if s_axis_tvalid = '1' and event_valid_reg = '0' then
                    if have_low_word = '0' then
                        low_word <= s_axis_tdata;
                        have_low_word <= '1';
                    else
                        event_reg <= s_axis_tdata & low_word;
                        event_valid_reg <= '1';
                        have_low_word <= '0';
                    end if;
                end if;
            end if;
        end if;
    end process;
end RTL;
