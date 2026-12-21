library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

-- Bounded price-tick book. Events may be streamed from external DDR; active
-- orders and per-tick aggregate quantities are stored in BRAM-inferable arrays.
entity OrderBook is
    generic (
        ORDER_CAPACITY : positive := 1024;
        LEVEL_COUNT    : positive := 4096;
        BASE_PRICE     : natural  := 2000000;
        TICK_SIZE      : positive := 100
    );
    port (
        clk, rst : in std_logic;
        parsed_valid    : in std_logic;
        parsed_type     : in std_logic_vector(2 downto 0);
        parsed_side     : in std_logic;
        parsed_order_id : in std_logic_vector(31 downto 0);
        parsed_quantity : in std_logic_vector(31 downto 0);
        parsed_price    : in std_logic_vector(31 downto 0);
        event_ready     : out std_logic;
        best_bid        : out std_logic_vector(31 downto 0);
        best_bid_size   : out std_logic_vector(31 downto 0);
        best_ask        : out std_logic_vector(31 downto 0);
        best_ask_size   : out std_logic_vector(31 downto 0);
        book_valid      : out std_logic;
        update_done     : out std_logic;
        event_error     : out std_logic
    );
end OrderBook;

architecture RTL of OrderBook is
    function max_nat(a, b : natural) return natural is
    begin
        if a > b then return a; 
        else return b; 
        end if;
    end function;
    
    constant CLEAR_COUNT : positive := max_nat(LEVEL_COUNT, ORDER_CAPACITY);
    subtype word_t is std_logic_vector(31 downto 0);
    type word_mem_t is array (0 to ORDER_CAPACITY-1) of word_t;
    type level_index_mem_t is array (0 to ORDER_CAPACITY-1) of integer range -1 to LEVEL_COUNT-1;
    type bit_mem_t is array (0 to ORDER_CAPACITY-1) of std_logic;
    type level_mem_t is array (0 to LEVEL_COUNT-1) of unsigned(31 downto 0);

    -- Separate clocked arrays give Vivado the opportunity to infer BRAMs.
    signal order_id_mem, order_qty_mem : word_mem_t;
    signal order_level_mem : level_index_mem_t;
    signal order_side_mem, order_valid_mem : bit_mem_t;
    signal bid_qty_mem, ask_qty_mem : level_mem_t;

    type state_t is (CLEAR_MEMORY, IDLE, FIND_DUPLICATE, FIND_FREE, FIND_ORDER,
                     ADD_LEVEL, REDUCE_LEVEL, REDUCE_ORDER,
                     SCAN_BID, SCAN_ASK, FINISH_EVENT);
    signal state : state_t := CLEAR_MEMORY;
    signal clear_index : integer range 0 to CLEAR_COUNT-1 := 0;
    signal scan_index : integer range 0 to ORDER_CAPACITY-1 := 0;
    signal level_scan_index : integer range -1 to LEVEL_COUNT := 0;
    signal event_type_reg : std_logic_vector(2 downto 0) := (others => '0');
    signal event_side_reg : std_logic := '0';
    signal event_id_reg, event_qty_reg : word_t := (others => '0');
    signal event_level_reg : integer range -1 to LEVEL_COUNT-1 := -1;
    signal order_slot_reg : integer range -1 to ORDER_CAPACITY-1 := -1;
    signal remaining_qty_reg : unsigned(31 downto 0) := (others => '0');
    signal bid_best_index, ask_best_index : integer range -1 to LEVEL_COUNT-1 := -1;
    signal ready_reg, initialized_reg, done_reg, error_reg : std_logic := '0';
    signal bid_price_reg, bid_size_reg, ask_price_reg, ask_size_reg : word_t := (others => '0');

    function price_to_level(price : word_t) return integer is
        variable p : unsigned(31 downto 0);
        variable p_int, delta : integer;
    begin
        p := unsigned(price);
        if p > to_unsigned(2147483647, 32) then return -1; end if;
        p_int := to_integer(p);
        delta := p_int - BASE_PRICE;
        if delta < 0 or (delta mod TICK_SIZE) /= 0 then return -1; end if;
        if delta / TICK_SIZE >= LEVEL_COUNT then return -1; end if;
        return delta / TICK_SIZE;
    end function;

    function level_to_price(i : integer) return word_t is
        variable p : natural;
    begin
        p := BASE_PRICE + natural(i) * TICK_SIZE;
        return std_logic_vector(to_unsigned(p, 32));
    end function;
begin
    event_ready <= ready_reg;
    best_bid <= bid_price_reg;
    best_bid_size <= bid_size_reg;
    best_ask <= ask_price_reg;
    best_ask_size <= ask_size_reg;
    book_valid <= initialized_reg;
    update_done <= done_reg;
    event_error <= error_reg;

    process(clk)
        variable idx : integer;
        variable reduction : unsigned(31 downto 0);
        variable new_qty : unsigned(31 downto 0);
    begin
        if rising_edge(clk) then
            done_reg <= '0';
            error_reg <= '0';
            if rst = '1' then
                state <= CLEAR_MEMORY;
                clear_index <= 0;
                ready_reg <= '0';
                initialized_reg <= '0';
                bid_best_index <= -1;
                ask_best_index <= -1;
                bid_price_reg <= (others => '0');
                bid_size_reg <= (others => '0');
                ask_price_reg <= (others => '0');
                ask_size_reg <= (others => '0');
                order_slot_reg <= -1;
            else
                case state is
                    when CLEAR_MEMORY =>
                        if clear_index < LEVEL_COUNT then
                            bid_qty_mem(clear_index) <= (others => '0');
                            ask_qty_mem(clear_index) <= (others => '0');
                        end if;
                        if clear_index < ORDER_CAPACITY then
                            order_valid_mem(clear_index) <= '0';
                            order_level_mem(clear_index) <= -1;
                        end if;
                        if clear_index = CLEAR_COUNT-1 then
                            clear_index <= 0;
                            ready_reg <= '1';
                            initialized_reg <= '1';
                            state <= IDLE;
                        else
                            clear_index <= clear_index + 1;
                        end if;

                    when IDLE =>
                        if parsed_valid = '1' and ready_reg = '1' then
                            ready_reg <= '0';
                            event_type_reg <= parsed_type;
                            event_side_reg <= parsed_side;
                            event_id_reg <= parsed_order_id;
                            event_qty_reg <= parsed_quantity;
                            event_level_reg <= price_to_level(parsed_price);
                            scan_index <= 0;
                            order_slot_reg <= -1;
                            if parsed_type = "001" then
                                if price_to_level(parsed_price) < 0 or unsigned(parsed_quantity) = 0 then
                                    error_reg <= '1'; state <= FINISH_EVENT;
                                else
                                    state <= FIND_DUPLICATE;
                                end if;
                            elsif parsed_type = "010" or parsed_type = "011" or parsed_type = "100" then
                                state <= FIND_ORDER;
                            else
                                -- Hidden executions (5) and halts (7) do not
                                -- change visible resting depth.
                                state <= FINISH_EVENT;
                            end if;
                        end if;

                    when FIND_DUPLICATE =>
                        if order_valid_mem(scan_index) = '1' and order_id_mem(scan_index) = event_id_reg then
                            error_reg <= '1'; state <= FINISH_EVENT;
                        elsif scan_index = ORDER_CAPACITY-1 then
                            scan_index <= 0; state <= FIND_FREE;
                        else scan_index <= scan_index + 1;
                        end if;

                    when FIND_FREE =>
                        if order_valid_mem(scan_index) = '0' then
                            order_slot_reg <= scan_index;
                            order_id_mem(scan_index) <= event_id_reg;
                            order_qty_mem(scan_index) <= event_qty_reg;
                            order_level_mem(scan_index) <= event_level_reg;
                            order_side_mem(scan_index) <= event_side_reg;
                            order_valid_mem(scan_index) <= '1';
                            state <= ADD_LEVEL;
                        elsif scan_index = ORDER_CAPACITY-1 then
                            error_reg <= '1'; state <= FINISH_EVENT;
                        else scan_index <= scan_index + 1;
                        end if;

                    when FIND_ORDER =>
                        if order_valid_mem(scan_index) = '1' and order_id_mem(scan_index) = event_id_reg then
                            order_slot_reg <= scan_index;
                            state <= REDUCE_LEVEL;
                        elsif scan_index = ORDER_CAPACITY-1 then
                            error_reg <= '1'; state <= FINISH_EVENT;
                        else scan_index <= scan_index + 1;
                        end if;

                    when ADD_LEVEL =>
                        idx := event_level_reg;
                        if event_side_reg = '1' then
                            new_qty := bid_qty_mem(idx) + unsigned(event_qty_reg);
                            bid_qty_mem(idx) <= new_qty;
                            if bid_best_index < idx then bid_best_index <= idx; end if;
                        else
                            new_qty := ask_qty_mem(idx) + unsigned(event_qty_reg);
                            ask_qty_mem(idx) <= new_qty;
                            if ask_best_index = -1 or ask_best_index > idx then ask_best_index <= idx; end if;
                        end if;
                        state <= FINISH_EVENT;

                    when REDUCE_LEVEL =>
                        idx := order_level_mem(order_slot_reg);
                        if event_type_reg = "011" then
                            reduction := unsigned(order_qty_mem(order_slot_reg));
                        else
                            reduction := unsigned(event_qty_reg);
                        end if;
                        if reduction > unsigned(order_qty_mem(order_slot_reg)) then
                            reduction := unsigned(order_qty_mem(order_slot_reg));
                        end if;
                        remaining_qty_reg <= unsigned(order_qty_mem(order_slot_reg)) - reduction;
                        if order_side_mem(order_slot_reg) = '1' then
                            bid_qty_mem(idx) <= bid_qty_mem(idx) - reduction;
                            if bid_qty_mem(idx) = reduction and idx = bid_best_index then
                                level_scan_index <= idx - 1; state <= SCAN_BID;
                            else state <= REDUCE_ORDER;
                            end if;
                        else
                            ask_qty_mem(idx) <= ask_qty_mem(idx) - reduction;
                            if ask_qty_mem(idx) = reduction and idx = ask_best_index then
                                level_scan_index <= idx + 1; state <= SCAN_ASK;
                            else state <= REDUCE_ORDER;
                            end if;
                        end if;

                    when REDUCE_ORDER =>
                        if remaining_qty_reg = 0 then
                            order_valid_mem(order_slot_reg) <= '0';
                            order_level_mem(order_slot_reg) <= -1;
                            order_qty_mem(order_slot_reg) <= (others => '0');
                        else
                            order_qty_mem(order_slot_reg) <= std_logic_vector(remaining_qty_reg);
                        end if;
                        state <= FINISH_EVENT;

                    when SCAN_BID =>
                        if level_scan_index < 0 then
                            bid_best_index <= -1; bid_price_reg <= (others => '0'); bid_size_reg <= (others => '0');
                            state <= REDUCE_ORDER;
                        elsif bid_qty_mem(level_scan_index) /= 0 then
                            bid_best_index <= level_scan_index;
                            bid_price_reg <= level_to_price(level_scan_index);
                            bid_size_reg <= std_logic_vector(bid_qty_mem(level_scan_index));
                            state <= REDUCE_ORDER;
                        else level_scan_index <= level_scan_index - 1;
                        end if;

                    when SCAN_ASK =>
                        if level_scan_index >= LEVEL_COUNT then
                            ask_best_index <= -1; ask_price_reg <= (others => '0'); ask_size_reg <= (others => '0');
                            state <= REDUCE_ORDER;
                        elsif ask_qty_mem(level_scan_index) /= 0 then
                            ask_best_index <= level_scan_index;
                            ask_price_reg <= level_to_price(level_scan_index);
                            ask_size_reg <= std_logic_vector(ask_qty_mem(level_scan_index));
                            state <= REDUCE_ORDER;
                        else level_scan_index <= level_scan_index + 1;
                        end if;

                    when FINISH_EVENT =>
                        if bid_best_index >= 0 then
                            bid_price_reg <= level_to_price(bid_best_index);
                            bid_size_reg <= std_logic_vector(bid_qty_mem(bid_best_index));
                        end if;
                        if ask_best_index >= 0 then
                            ask_price_reg <= level_to_price(ask_best_index);
                            ask_size_reg <= std_logic_vector(ask_qty_mem(ask_best_index));
                        end if;
                        done_reg <= '1';
                        ready_reg <= '1';
                        state <= IDLE;
                end case;
            end if;
        end if;
    end process;
end RTL;
