----------------------------------------------------------------------------------
-- Company: 
-- Engineer: 
-- 
-- Create Date: 07.09.2026 12:42:49
-- Design Name: 
-- Module Name: FeedParser - Behavioral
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

-- The input is a packed event word, not an ASCII/CSV row. See the field
-- layout on the entity ports below.

-- Uncomment the following library declaration if instantiating
-- any Xilinx leaf cells in this code.
--library UNISIM;
--use UNISIM.VComponents.all;

entity FeedParserDDR is
  Port (clk : in std_logic;
        rst : in std_logic;
        
        -- Packed event layout (MSB to LSB):
        -- [127:125] LOBSTER type (1, 2, 3, 4, 5, or 7)
        -- [124]     direction (1=buy/+1, 0=sell/-1); ignored for type 7
        -- [123:92]  order ID
        -- [91:60]   size / quantity
        -- [59:28]   price in dollars * 10000
        -- [27:0]    reserved, ignored
        in_event : in std_logic_vector(127 downto 0);
        event_valid : in std_logic;
        input_ready : out std_logic;
        
        -- parsed event
        parsed_valid    : out std_logic;
        parsed_ready    : in std_logic;
        parsed_type     : out std_logic_vector(2 downto 0);
        parsed_side     : out std_logic;
        parsed_order_id : out std_logic_vector(31 downto 0);
        parsed_quantity : out std_logic_vector(31 downto 0);
        parsed_price    : out std_logic_vector(31 downto 0)
        );
end FeedParserDDR;

architecture Behavioral of FeedParserDDR is
    signal parsed_valid_reg : std_logic := '0';
    constant MSG_SUBMISSION   : std_logic_vector(2 downto 0) := "001";
    constant MSG_CANCEL       : std_logic_vector(2 downto 0) := "010";
    constant MSG_DELETE       : std_logic_vector(2 downto 0) := "011";
    constant MSG_EXEC_VISIBLE : std_logic_vector(2 downto 0) := "100";
    constant MSG_EXEC_HIDDEN  : std_logic_vector(2 downto 0) := "101";
    constant MSG_HALT         : std_logic_vector(2 downto 0) := "111";
begin

    -- One-entry elastic stage. The upstream streamer must hold its event
    -- until input_ready is high; parsed fields remain stable under backpressure.
    parsed_valid <= parsed_valid_reg;
    input_ready <= '1' when parsed_valid_reg = '0' or parsed_ready = '1' else '0';

    process(clk)
    begin
        if rising_edge(clk) then

            if rst = '1' then
                parsed_valid_reg <= '0';
                parsed_type <= (others => '0');
                parsed_side <= '0';
                parsed_order_id <= (others => '0');
                parsed_quantity <= (others => '0');
                parsed_price <= (others => '0');
            else
                if parsed_ready = '1' or parsed_valid_reg = '0' then
                    parsed_valid_reg <= '0';
                end if;

                if event_valid = '1' and (parsed_valid_reg = '0' or parsed_ready = '1') then
                    -- Preserve the LOBSTER numeric code for downstream logic.
                    case in_event(127 downto 125) is
                        when MSG_SUBMISSION | MSG_CANCEL | MSG_DELETE |
                             MSG_EXEC_VISIBLE | MSG_EXEC_HIDDEN | MSG_HALT =>
                            parsed_type <= in_event(127 downto 125);
                            parsed_order_id <= in_event(123 downto 92);
                            parsed_quantity <= in_event(91 downto 60);
                            parsed_price <= in_event(59 downto 28);

                            -- Normalize LOBSTER's +1/-1 direction to a bit:
                            -- buy='1', sell='0'. Halt messages have no side.
                            if in_event(127 downto 125) = MSG_HALT then
                                parsed_side <= '0';
                            else
                                parsed_side <= in_event(124);
                            end if;
                            parsed_valid_reg <= '1';
                        when others =>
                            -- Do not forward reserved/invalid type codes.
                            parsed_type <= (others => '0');
                            parsed_side <= '0';
                            parsed_order_id <= (others => '0');
                            parsed_quantity <= (others => '0');
                            parsed_price <= (others => '0');
                    end case;
                end if;
            end if;
        end if;
    end process;

end Behavioral;
