----------------------------------------------------------------------------------
-- Company: 
-- Engineer: 
-- 
-- Create Date: 14.10.2026 02:25:55
-- Design Name: 
-- Module Name: BRAMStreamer - Behavioral
-- Project Name: 
-- Target Devices: 
-- Tool Versions: 
-- Description: 
-- 
-- Dependencies: 
-- 
-- Revision:
-- Revision 0.01 - File Created
-- Additional Comments:
-- 
----------------------------------------------------------------------------------


library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;
-- Uncomment the following library declaration if using
-- arithmetic functions with Signed or Unsigned values
--use IEEE.NUMERIC_STD.ALL;

-- Uncomment the following library declaration if instantiating
-- any Xilinx leaf cells in this code.
--library UNISIM;
--use UNISIM.VComponents.all;

entity BRAMStreamer is
    Port (
            clk          : in  std_logic;
            rst          : in  std_logic;
            start_stream : in  std_logic;
            depth_count  : in  std_logic_vector(15 downto 0); -- Number of 128-bit events
            
            -- BRAM Port B (128-bit Read Interface)
            bram_addr    : out std_logic_vector(15 downto 0);
            bram_dout    : in  std_logic_vector(127 downto 0);
            
            -- Stream out to FeedParser
            out_event    : out std_logic_vector(127 downto 0);
            event_valid  : out std_logic;
            event_ready  : in  std_logic
        );
end BRAMStreamer;

architecture Behavioral of BRAMStreamer is
    type state_type is (IDLE, PRIME_READ, CAPTURE_READ, HOLD_EVENT);
    signal state    : state_type := IDLE;
    signal addr_reg : unsigned(15 downto 0) := (others => '0'); 
begin

process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= IDLE;
                addr_reg    <= (others => '0');
                event_valid <= '0';
                out_event   <= (others => '0');
            else
                case state is
                    when IDLE =>
                        event_valid <= '0';
                        if start_stream = '1' then
                            state    <= PRIME_READ;
                            addr_reg <= (others => '0');
                        end if;

                    -- Allow a synchronous BRAM read to register data for
                    -- the current address before capturing it.
                    when PRIME_READ =>
                        event_valid <= '0';
                        if addr_reg < unsigned(depth_count) then
                            state <= CAPTURE_READ;
                        else
                            event_valid <= '0';
                            state       <= IDLE;
                        end if;

                    when CAPTURE_READ =>
                        out_event <= bram_dout;
                        event_valid <= '1';
                        state <= HOLD_EVENT;

                    -- Keep the event and address stable until accepted.
                    when HOLD_EVENT =>
                        if event_ready = '1' then
                            event_valid <= '0';
                            addr_reg <= addr_reg + 1;
                            state <= PRIME_READ;
                        end if;
                end case;
            end if;
        end if;
    end process;

    bram_addr <= std_logic_vector(addr_reg);

end Behavioral;
