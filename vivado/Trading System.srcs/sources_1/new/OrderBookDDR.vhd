library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

-- Event-serialized bounded price-level book. Active-order records and aggregate
-- levels are synchronous BRAMs. Open addressing keeps ID lookup short without
-- expanding the Zybo's LUTRAM footprint as ORDER_CAPACITY grows.
-- Best bid/ask recovery after the best level empties uses a two-level occupancy
-- bitmap per side (64-bit summary register + LEVEL_COUNT/64 words of 64 bits kept in
-- LUT-RAM) and priority encoders, so it takes a fixed 5 cycles instead of walking the
-- levels one by one. Bitmap words are updated by read-modify-write alongside the
-- level BRAM accesses, so the add/reduce paths take no extra cycles.
entity OrderBookDDR is
    generic (
        ORDER_CAPACITY : positive := 16384;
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
        event_error     : out std_logic;
        -- ILA debug taps. All are driven from registers updated on the same
        -- clock edge as the FSM, so they line up cycle-for-cycle with the
        -- handshake signals. Leave them open in non-debug builds.
        dbg_state        : out std_logic_vector(4 downto 0);  -- state code, see state_code()
        dbg_state_change : out std_logic;                     -- '1' on the first cycle of a new state
        dbg_event_start  : out std_logic;                     -- accept handshake (IDLE and parsed_valid)
        dbg_event_index  : out std_logic_vector(19 downto 0); -- 0-based LOBSTER row of the current/last event
        dbg_latency      : out std_logic_vector(15 downto 0); -- cycles since accept; final value while update_done='1'
        dbg_cycle        : out std_logic_vector(31 downto 0); -- free-running timestamp since reset
        dbg_event_type   : out std_logic_vector(2 downto 0);
        dbg_event_side   : out std_logic;
        dbg_order_id     : out std_logic_vector(31 downto 0);
        dbg_quantity     : out std_logic_vector(31 downto 0);
        dbg_price        : out std_logic_vector(31 downto 0);
        dbg_level        : out std_logic_vector(15 downto 0); -- signed price-level index touched by the event
        dbg_probe_count  : out std_logic_vector(7 downto 0);  -- hash probes so far (saturates at 255)
        dbg_path         : out std_logic_vector(21 downto 0); -- one bit per state visited by this event
        dbg_event_error  : out std_logic                      -- sticky per event: an error pulse occurred
    );
end OrderBookDDR;

architecture RTL of OrderBookDDR is
    function max_nat(a, b : natural) return natural is
    begin if a > b then return a; else return b; end if; end function;
    function clog2(n : positive) return positive is
        variable v : natural := n - 1;
        variable bits : positive := 1;
    begin
        while v > 1 loop v := v / 2; bits := bits + 1; end loop;
        return bits;
    end function;
    function hash_id(id : std_logic_vector(31 downto 0)) return natural is
        variable mixed : unsigned(13 downto 0);
    begin
        mixed := unsigned(id(13 downto 0)) xor unsigned(id(27 downto 14)) xor
                 resize(unsigned(id(31 downto 28)), 14);
        return to_integer(mixed) mod ORDER_CAPACITY;
    end function;
    function next_slot(i : natural) return natural is
    begin if i = ORDER_CAPACITY-1 then return 0; else return i+1; end if; end function;
    function level_to_price(i : integer) return std_logic_vector is
        variable p : natural;
    begin
        p := BASE_PRICE + natural(i) * TICK_SIZE;
        return std_logic_vector(to_unsigned(p, 32));
    end function;

    constant LEVEL_MEMORY_SIZE : positive := 2 * LEVEL_COUNT;
    constant CLEAR_COUNT : positive := max_nat(LEVEL_MEMORY_SIZE, ORDER_CAPACITY);
    constant PRICE_WIDTH : positive := clog2(BASE_PRICE + (LEVEL_COUNT-1)*TICK_SIZE + 1);
    constant DELTA_WIDTH : positive := clog2(max_nat(LEVEL_COUNT*TICK_SIZE, TICK_SIZE+1));
    constant REMAINDER_WIDTH : positive := clog2(2*TICK_SIZE);
    constant LEVEL_INDEX_WIDTH : positive := clog2(LEVEL_COUNT);
    constant META_WIDTH : positive := LEVEL_INDEX_WIDTH + 3;
    constant META_LEVEL_LSB : natural := 3;
    constant META_LEVEL_MSB : natural := 2 + LEVEL_INDEX_WIDTH;
    subtype delta_t is unsigned(DELTA_WIDTH-1 downto 0);
    subtype remainder_t is unsigned(REMAINDER_WIDTH-1 downto 0);
    subtype word_t is std_logic_vector(31 downto 0);
    subtype meta_t is std_logic_vector(META_WIDTH-1 downto 0);
    type word_mem_t is array (0 to ORDER_CAPACITY-1) of word_t;
    type level_index_mem_t is array (0 to ORDER_CAPACITY-1) of unsigned(LEVEL_INDEX_WIDTH-1 downto 0);
    type meta_mem_t is array (0 to ORDER_CAPACITY-1) of meta_t;
    type level_mem_t is array (0 to LEVEL_MEMORY_SIZE-1) of unsigned(31 downto 0);

    signal order_id_mem, order_qty_mem : word_mem_t;
    signal order_level_mem : level_index_mem_t;
    signal order_meta_mem : meta_mem_t;
    signal order_addr : natural range 0 to ORDER_CAPACITY-1 := 0;
    signal order_id_din, order_qty_din, order_id_q, order_qty_q : word_t := (others=>'0');
    signal order_level_din, order_level_q : unsigned(LEVEL_INDEX_WIDTH-1 downto 0) := (others=>'0');
    signal order_meta_din, order_meta_q : meta_t := (others=>'0');
    signal order_mem_we, order_meta_we : std_logic := '0';

    signal level_qty_mem : level_mem_t;
    signal level_addr : integer range 0 to LEVEL_MEMORY_SIZE-1 := 0;
    signal level_din, level_q : unsigned(31 downto 0) := (others=>'0');
    signal level_we : std_logic := '0';

    attribute ram_style : string;
    attribute ram_style of order_id_mem : signal is "block";
    attribute ram_style of order_qty_mem : signal is "block";
    attribute ram_style of order_level_mem : signal is "block";
    attribute ram_style of order_meta_mem : signal is "block";
    attribute ram_style of level_qty_mem : signal is "block";

    type state_t is (CLEAR_MEMORY, IDLE, PRICE_RANGE, PRICE_DELTA,
        PRICE_DIVIDE, PRICE_MODULO, LOOKUP_READ, LOOKUP_CHECK,
        INSERT_WRITE, ADD_LEVEL_READ, ADD_LEVEL_WRITE,
        REDUCE_LEVEL_READ, REDUCE_CALC, REDUCE_LEVEL_WRITE,
        REDUCE_ORDER, ORDER_WRITEBACK, BM_SUMMARY, BM_WORD,
        BM_BIT, BM_READ, BM_CAPTURE, FINISH_EVENT);
    signal state : state_t := CLEAR_MEMORY;

    -- Stable numeric codes for the ILA (independent of FSM re-encoding).
    function state_code(s : state_t) return natural is
    begin
        case s is
            when CLEAR_MEMORY       => return 0;
            when IDLE               => return 1;
            when PRICE_RANGE        => return 2;
            when PRICE_DELTA        => return 3;
            when PRICE_DIVIDE       => return 4;
            when PRICE_MODULO       => return 5;
            when LOOKUP_READ        => return 6;
            when LOOKUP_CHECK       => return 7;
            when INSERT_WRITE       => return 8;
            when ADD_LEVEL_READ     => return 9;
            when ADD_LEVEL_WRITE    => return 10;
            when REDUCE_LEVEL_READ  => return 11;
            when REDUCE_CALC        => return 12;
            when REDUCE_LEVEL_WRITE => return 13;
            when REDUCE_ORDER       => return 14;
            when ORDER_WRITEBACK    => return 15;
            when BM_SUMMARY         => return 16;
            when BM_WORD            => return 17;
            when BM_BIT             => return 18;
            when BM_READ            => return 19;
            when FINISH_EVENT       => return 20;
            when BM_CAPTURE         => return 21;
        end case;
    end function;
    signal clear_index : natural range 0 to CLEAR_COUNT-1 := 0;
    signal hash_index : natural range 0 to ORDER_CAPACITY-1 := 0;
    signal probe_count : natural range 0 to ORDER_CAPACITY-1 := 0;
    signal tombstone_slot : integer range -1 to ORDER_CAPACITY-1 := -1;
    signal order_slot_reg : natural range 0 to ORDER_CAPACITY-1 := 0;
    signal record_id_reg, record_qty_reg : word_t := (others=>'0');
    signal record_level_reg : unsigned(LEVEL_INDEX_WIDTH-1 downto 0) := (others=>'0');
    signal record_meta_reg : meta_t := (others=>'0');
    signal event_type_reg : std_logic_vector(2 downto 0) := (others=>'0');
    signal event_side_reg : std_logic := '0';
    signal event_id_reg, event_qty_reg, event_price_reg : word_t := (others=>'0');
    signal event_delta_reg : delta_t := (others=>'0');
    signal divide_quotient_reg : delta_t := (others=>'0');
    signal divide_remainder_reg : remainder_t := (others=>'0');
    signal divide_count : natural range 0 to DELTA_WIDTH-1 := 0;
    signal event_level_reg : integer range -1 to LEVEL_COUNT-1 := -1;
    signal remaining_qty_reg, order_qty_read_reg, reduction_reg : unsigned(31 downto 0) := (others=>'0');
    signal bid_best_index, ask_best_index : integer range -1 to LEVEL_COUNT-1 := -1;
    signal level_scan_index : integer range -1 to LEVEL_COUNT := 0;
    signal ready_reg, initialized_reg, done_reg, error_reg : std_logic := '0';
    signal bid_price_reg, bid_size_reg, ask_price_reg, ask_size_reg : word_t := (others=>'0');

    -- Price-level occupancy bitmaps: bit i of a side is '1' exactly when that
    -- side's level i has a non-zero aggregate quantity. *_sum(w) = OR of word w.
    -- Words live in one LUT-RAM: ask words at 0..BM_WORDS-1, bid words above.
    constant BM_WORDS : positive := LEVEL_COUNT / 64;
    subtype bm_word_t is std_logic_vector(63 downto 0);
    type bm_ram_t is array (0 to 2*BM_WORDS-1) of bm_word_t;
    constant BM_ZERO : bm_word_t := (others=>'0');
    signal bm_ram : bm_ram_t := (others=>(others=>'0'));
    attribute ram_style of bm_ram : signal is "distributed";
    signal bm_addr : natural range 0 to 2*BM_WORDS-1 := 0;
    signal bm_we : std_logic := '0';
    signal bm_wdata, bm_rdata : bm_word_t := (others=>'0');
    signal bid_sum, ask_sum : std_logic_vector(BM_WORDS-1 downto 0) := (others=>'0');
    signal bm_word_index : natural range 0 to BM_WORDS-1 := 0;
    signal bm_word_reg, bm_word_clr_reg : bm_word_t := (others=>'0');
    signal bm_clr_nonzero_reg, bm_clear_pending : std_logic := '0';

    function bm_side_base(side : std_logic) return natural is
    begin if side = '1' then return BM_WORDS; else return 0; end if; end function;
    function onehot64(i : natural) return bm_word_t is
        variable v : bm_word_t := (others=>'0');
    begin v(i) := '1'; return v; end function;

    -- Position of the highest / lowest '1' bit (0 when the vector is zero; callers
    -- test for zero separately). No negative sentinel and no early return: the
    -- earlier -1-returning version was synthesized differently from simulation.
    function msb_pos(v : std_logic_vector) return natural is
        variable r : natural := 0;
    begin
        for i in v'low to v'high loop
            if v(i) = '1' then r := i - v'low; end if;
        end loop;
        return r;
    end function;
    function lsb_pos(v : std_logic_vector) return natural is
        variable r : natural := 0;
    begin
        for i in v'high downto v'low loop
            if v(i) = '1' then r := i - v'low; end if;
        end loop;
        return r;
    end function;
    constant SUM_ZERO : std_logic_vector(BM_WORDS-1 downto 0) := (others=>'0');

    -- ILA debug state (does not feed back into the book logic).
    signal dbg_accept      : std_logic;
    signal dbg_code        : natural range 0 to 21;
    signal dbg_prev_code   : natural range 0 to 21 := 0;
    signal dbg_seq_reg     : unsigned(19 downto 0) := (others=>'0');
    signal dbg_index_reg   : unsigned(19 downto 0) := (others=>'1');
    signal dbg_latency_reg : unsigned(15 downto 0) := (others=>'0');
    signal dbg_cycle_reg   : unsigned(31 downto 0) := (others=>'0');
    signal dbg_path_reg    : std_logic_vector(21 downto 0) := (others=>'0');
    signal dbg_error_reg   : std_logic := '0';
begin
    assert LEVEL_COUNT mod 64 = 0 and LEVEL_COUNT <= 4096
        report "OrderBookDDR: LEVEL_COUNT must be a multiple of 64 and at most 4096" severity failure;

    event_ready <= ready_reg;
    best_bid <= bid_price_reg; best_bid_size <= bid_size_reg;
    best_ask <= ask_price_reg; best_ask_size <= ask_size_reg;
    book_valid <= initialized_reg; update_done <= done_reg; event_error <= error_reg;

    -- ILA debug taps --------------------------------------------------------
    -- Same accept condition as the IDLE branch of the FSM below.
    dbg_accept <= '1' when state = IDLE and parsed_valid = '1' and ready_reg = '1' else '0';
    dbg_code <= state_code(state);
    dbg_state <= std_logic_vector(to_unsigned(dbg_code, 5));
    dbg_state_change <= '1' when dbg_code /= dbg_prev_code else '0';
    dbg_event_start <= dbg_accept;
    dbg_event_index <= std_logic_vector(dbg_index_reg);
    dbg_latency <= std_logic_vector(dbg_latency_reg);
    dbg_cycle <= std_logic_vector(dbg_cycle_reg);
    dbg_event_type <= event_type_reg;
    dbg_event_side <= event_side_reg;
    dbg_order_id <= event_id_reg;
    dbg_quantity <= event_qty_reg;
    dbg_price <= event_price_reg;
    dbg_level <= std_logic_vector(to_signed(event_level_reg, 16)) when event_type_reg = "001"
                 else std_logic_vector(resize(record_level_reg, 16));
    dbg_probe_count <= std_logic_vector(to_unsigned(probe_count, 8)) when probe_count < 255
                       else (others => '1');
    dbg_path <= dbg_path_reg;
    dbg_event_error <= dbg_error_reg;

    process(clk)
    begin
        if rising_edge(clk) then
            dbg_prev_code <= dbg_code;
            if rst = '1' then
                dbg_seq_reg <= (others=>'0'); dbg_index_reg <= (others=>'1');
                dbg_latency_reg <= (others=>'0'); dbg_cycle_reg <= (others=>'0');
                dbg_path_reg <= (others=>'0'); dbg_error_reg <= '0';
            else
                dbg_cycle_reg <= dbg_cycle_reg + 1;
                if dbg_accept = '1' then
                    -- New event: its index is the number of events accepted before it.
                    dbg_index_reg <= dbg_seq_reg;
                    dbg_seq_reg <= dbg_seq_reg + 1;
                    dbg_latency_reg <= (others=>'0');
                    dbg_path_reg <= (others=>'0');
                    dbg_error_reg <= '0';
                elsif state /= IDLE and state /= CLEAR_MEMORY then
                    if dbg_latency_reg /= to_unsigned(65535, 16) then
                        dbg_latency_reg <= dbg_latency_reg + 1;
                    end if;
                    dbg_path_reg(dbg_code) <= '1';
                    if error_reg = '1' then dbg_error_reg <= '1'; end if;
                end if;
            end if;
        end if;
    end process;
    -------------------------------------------------------------------------

    -- Each order table is a one-read/one-write synchronous BRAM. The explicit
    -- LOOKUP_READ/LOOKUP_CHECK states account for its registered read latency.
    process(state, clear_index, hash_index, order_slot_reg, event_id_reg,
            event_qty_reg, event_level_reg, event_side_reg, record_id_reg,
            record_qty_reg, record_level_reg, record_meta_reg)
        variable m : meta_t;
    begin
        order_addr <= 0; order_id_din <= (others=>'0'); order_qty_din <= (others=>'0');
        order_level_din <= (others=>'0'); order_meta_din <= (others=>'0');
        order_mem_we <= '0'; order_meta_we <= '0';
        case state is
            when CLEAR_MEMORY =>
                if clear_index < ORDER_CAPACITY then
                    order_addr <= clear_index; order_meta_we <= '1';
                end if;
            when LOOKUP_READ => order_addr <= hash_index;
            when INSERT_WRITE =>
                order_addr <= order_slot_reg; order_mem_we <= '1'; order_meta_we <= '1';
                order_id_din <= event_id_reg; order_qty_din <= event_qty_reg;
                order_level_din <= to_unsigned(event_level_reg, LEVEL_INDEX_WIDTH);
                m := (others=>'0'); m(1 downto 0) := "01"; m(2) := event_side_reg;
                m(META_LEVEL_MSB downto META_LEVEL_LSB) := std_logic_vector(to_unsigned(event_level_reg, LEVEL_INDEX_WIDTH));
                order_meta_din <= m;
            when ORDER_WRITEBACK =>
                order_addr <= order_slot_reg; order_mem_we <= '1'; order_meta_we <= '1';
                order_id_din <= record_id_reg; order_qty_din <= record_qty_reg;
                order_level_din <= record_level_reg; order_meta_din <= record_meta_reg;
            when others => null;
        end case;
        if state = CLEAR_MEMORY then order_meta_din <= (others=>'0'); end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if order_mem_we='1' then
                order_id_mem(order_addr) <= order_id_din;
                order_qty_mem(order_addr) <= order_qty_din;
                order_level_mem(order_addr) <= order_level_din;
            else
                order_id_q <= order_id_mem(order_addr);
                order_qty_q <= order_qty_mem(order_addr);
                order_level_q <= order_level_mem(order_addr);
            end if;
            if order_meta_we='1' then order_meta_mem(order_addr) <= order_meta_din;
            else order_meta_q <= order_meta_mem(order_addr); end if;
        end if;
    end process;

    process(state, clear_index, event_side_reg, event_level_reg, level_scan_index,
            level_q, event_qty_reg, reduction_reg, order_slot_reg,
            record_level_reg, record_meta_reg)
        variable idx : integer;
    begin
        level_addr <= 0; level_din <= (others=>'0'); level_we <= '0';
        case state is
            when CLEAR_MEMORY =>
                if clear_index < LEVEL_MEMORY_SIZE then level_addr <= clear_index; level_we <= '1'; end if;
            when ADD_LEVEL_READ | ADD_LEVEL_WRITE =>
                if event_side_reg='1' then level_addr <= event_level_reg;
                else level_addr <= LEVEL_COUNT + event_level_reg; end if;
                if state=ADD_LEVEL_WRITE then level_din <= level_q + unsigned(event_qty_reg); level_we <= '1'; end if;
            -- Hold the target level address through REDUCE_CALC. The level
            -- memory has a registered read output; changing the address in
            -- this state would replace the saved quantity before WRITE.
            when REDUCE_LEVEL_READ | REDUCE_CALC | REDUCE_LEVEL_WRITE =>
                idx := to_integer(record_level_reg);
                if record_meta_reg(2)='1' then level_addr <= idx; else level_addr <= LEVEL_COUNT+idx; end if;
                if state=REDUCE_LEVEL_WRITE then level_din <= level_q-reduction_reg; level_we <= '1'; end if;
            -- Read the aggregate quantity of the new best level found by the bitmap.
            when BM_READ | BM_CAPTURE =>
                if level_scan_index >= 0 and level_scan_index < LEVEL_COUNT then
                    if record_meta_reg(2)='1' then level_addr <= level_scan_index;
                    else level_addr <= LEVEL_COUNT+level_scan_index; end if;
                end if;
            when others => null;
        end case;
    end process;
    process(clk)
    begin
        if rising_edge(clk) then
            if level_we='1' then level_qty_mem(level_addr) <= level_din;
            else level_q <= level_qty_mem(level_addr); end if;
        end if;
    end process;

    -- Occupancy-bitmap LUT-RAM (asynchronous read, synchronous write).
    --   ADD_LEVEL_READ      read the word of the new order's level
    --   ADD_LEVEL_WRITE     write it back with the level's bit set
    --   REDUCE_LEVEL_READ   read the word of the reduced order's level
    --   REDUCE_ORDER or BM_SUMMARY (the state after REDUCE_LEVEL_WRITE)
    --                       write it back with the bit cleared, if the level emptied
    --   BM_WORD             read the word picked by the summary priority encoder
    process(state, clear_index, event_side_reg, event_level_reg, record_meta_reg,
            record_level_reg, bm_word_index, bm_word_reg, bm_word_clr_reg, bm_clear_pending)
        variable lvl : unsigned(LEVEL_INDEX_WIDTH-1 downto 0);
    begin
        bm_addr <= 0; bm_we <= '0'; bm_wdata <= bm_word_clr_reg;
        case state is
            when CLEAR_MEMORY =>
                if clear_index < 2*BM_WORDS then
                    bm_addr <= clear_index; bm_we <= '1'; bm_wdata <= (others=>'0');
                end if;
            when ADD_LEVEL_READ | ADD_LEVEL_WRITE =>
                lvl := to_unsigned(event_level_reg, LEVEL_INDEX_WIDTH);
                bm_addr <= bm_side_base(event_side_reg) + to_integer(lvl(LEVEL_INDEX_WIDTH-1 downto 6));
                if state = ADD_LEVEL_WRITE then
                    bm_we <= '1';
                    bm_wdata <= bm_word_reg or onehot64(to_integer(lvl(5 downto 0)));
                end if;
            when REDUCE_LEVEL_READ | REDUCE_CALC | REDUCE_LEVEL_WRITE =>
                bm_addr <= bm_side_base(record_meta_reg(2)) + to_integer(record_level_reg(LEVEL_INDEX_WIDTH-1 downto 6));
            when REDUCE_ORDER | BM_SUMMARY =>
                bm_addr <= bm_side_base(record_meta_reg(2)) + to_integer(record_level_reg(LEVEL_INDEX_WIDTH-1 downto 6));
                bm_we <= bm_clear_pending;
            when BM_WORD =>
                bm_addr <= bm_side_base(record_meta_reg(2)) + bm_word_index;
            when others => null;
        end case;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if bm_we = '1' then bm_ram(bm_addr) <= bm_wdata; end if;
        end if;
    end process;
    bm_rdata <= bm_ram(bm_addr);

    process(clk)
        variable rem_step : remainder_t;
        variable quo_step : delta_t;
        variable red : unsigned(31 downto 0);
        variable new_qty : unsigned(31 downto 0);
        variable idx : integer;
        variable bm_w, bm_b : natural range 0 to 63;
        variable bm_v : bm_word_t;
        variable lvl_u : unsigned(LEVEL_INDEX_WIDTH-1 downto 0);
    begin
        if rising_edge(clk) then
            done_reg <= '0'; error_reg <= '0';
            if rst='1' then
                state<=CLEAR_MEMORY; clear_index<=0; ready_reg<='0'; initialized_reg<='0';
                bid_best_index<=-1; ask_best_index<=-1;
                bid_price_reg<=(others=>'0'); bid_size_reg<=(others=>'0');
                ask_price_reg<=(others=>'0'); ask_size_reg<=(others=>'0');
                divide_count<=0; divide_quotient_reg<=(others=>'0'); divide_remainder_reg<=(others=>'0');
                tombstone_slot<=-1; probe_count<=0; level_scan_index<=0;
                bid_sum<=(others=>'0'); ask_sum<=(others=>'0');   -- bm_ram is cleared in CLEAR_MEMORY
                bm_word_index<=0; bm_word_reg<=(others=>'0'); bm_word_clr_reg<=(others=>'0');
                bm_clr_nonzero_reg<='0'; bm_clear_pending<='0';
            else
                case state is
                    when CLEAR_MEMORY =>
                        if clear_index=CLEAR_COUNT-1 then
                            clear_index<=0; ready_reg<='1'; initialized_reg<='1'; state<=IDLE;
                        else clear_index<=clear_index+1; end if;
                    when IDLE =>
                        if parsed_valid='1' and ready_reg='1' then
                            ready_reg<='0'; event_type_reg<=parsed_type; event_side_reg<=parsed_side;
                            event_id_reg<=parsed_order_id; event_qty_reg<=parsed_quantity; event_price_reg<=parsed_price;
                            if parsed_type="001" then state<=PRICE_RANGE;
                            elsif parsed_type="010" or parsed_type="011" or parsed_type="100" then
                                hash_index<=hash_id(parsed_order_id); probe_count<=0; state<=LOOKUP_READ;
                            else state<=FINISH_EVENT; end if;
                        end if;
                    when PRICE_RANGE =>
                        if unsigned(event_price_reg)<to_unsigned(BASE_PRICE,32) or
                           unsigned(event_price_reg)>to_unsigned(BASE_PRICE+(LEVEL_COUNT-1)*TICK_SIZE,32) then
                            error_reg<='1'; state<=FINISH_EVENT;
                        else state<=PRICE_DELTA; end if;
                    when PRICE_DELTA =>
                        event_delta_reg<=resize(unsigned(event_price_reg(PRICE_WIDTH-1 downto 0))-to_unsigned(BASE_PRICE,PRICE_WIDTH),DELTA_WIDTH);
                        divide_count<=0; divide_quotient_reg<=(others=>'0'); divide_remainder_reg<=(others=>'0'); state<=PRICE_DIVIDE;
                    when PRICE_DIVIDE =>
                        rem_step:=shift_left(divide_remainder_reg,1); rem_step(0):=event_delta_reg(DELTA_WIDTH-1-divide_count);
                        quo_step:=divide_quotient_reg;
                        if rem_step>=to_unsigned(TICK_SIZE,REMAINDER_WIDTH) then
                            rem_step:=rem_step-to_unsigned(TICK_SIZE,REMAINDER_WIDTH); quo_step(DELTA_WIDTH-1-divide_count):='1';
                        else quo_step(DELTA_WIDTH-1-divide_count):='0'; end if;
                        divide_remainder_reg<=rem_step; divide_quotient_reg<=quo_step;
                        if divide_count=DELTA_WIDTH-1 then event_level_reg<=to_integer(quo_step); state<=PRICE_MODULO;
                        else divide_count<=divide_count+1; end if;
                    when PRICE_MODULO =>
                        if divide_remainder_reg/=to_unsigned(0,REMAINDER_WIDTH) or unsigned(event_qty_reg)=0 then
                            error_reg<='1'; state<=FINISH_EVENT;
                        else hash_index<=hash_id(event_id_reg); probe_count<=0; tombstone_slot<=-1; state<=LOOKUP_READ; end if;
                    when LOOKUP_READ => state<=LOOKUP_CHECK;
                    when LOOKUP_CHECK =>
                        if event_type_reg="001" then
                            if order_meta_q(1 downto 0)="01" then
                                if order_id_q=event_id_reg then error_reg<='1'; state<=FINISH_EVENT;
                                elsif probe_count=ORDER_CAPACITY-1 then
                                    if tombstone_slot>=0 then order_slot_reg<=tombstone_slot; state<=INSERT_WRITE;
                                    else error_reg<='1'; state<=FINISH_EVENT; end if;
                                else hash_index<=next_slot(hash_index); probe_count<=probe_count+1; state<=LOOKUP_READ; end if;
                            elsif order_meta_q(1 downto 0)="00" then
                                if tombstone_slot>=0 then order_slot_reg<=tombstone_slot; else order_slot_reg<=hash_index; end if;
                                state<=INSERT_WRITE;
                            else
                                if tombstone_slot<0 then tombstone_slot<=hash_index; end if;
                                if probe_count=ORDER_CAPACITY-1 then order_slot_reg<=hash_index; state<=INSERT_WRITE;
                                else hash_index<=next_slot(hash_index); probe_count<=probe_count+1; state<=LOOKUP_READ; end if;
                            end if;
                        elsif order_meta_q(1 downto 0)="01" and order_id_q=event_id_reg then
                            order_slot_reg<=hash_index; record_id_reg<=order_id_q; record_qty_reg<=order_qty_q;
                            record_level_reg<=order_level_q; record_meta_reg<=order_meta_q;
                            order_qty_read_reg<=unsigned(order_qty_q); state<=REDUCE_LEVEL_READ;
                        elsif order_meta_q(1 downto 0)="00" or probe_count=ORDER_CAPACITY-1 then
                            error_reg<='1'; state<=FINISH_EVENT;
                        else hash_index<=next_slot(hash_index); probe_count<=probe_count+1; state<=LOOKUP_READ; end if;
                    when INSERT_WRITE => state<=ADD_LEVEL_READ;
                    when ADD_LEVEL_READ => bm_word_reg<=bm_rdata; state<=ADD_LEVEL_WRITE;
                    when ADD_LEVEL_WRITE =>
                        idx:=event_level_reg; new_qty:=level_q+unsigned(event_qty_reg);
                        -- Quantity is non-zero here (PRICE_MODULO rejects 0), so the level is occupied;
                        -- the bitmap word itself is written by the bitmap RAM process in this state.
                        lvl_u:=to_unsigned(idx, LEVEL_INDEX_WIDTH);
                        bm_w:=to_integer(lvl_u(LEVEL_INDEX_WIDTH-1 downto 6));
                        if event_side_reg='1' then bid_sum(bm_w)<='1'; else ask_sum(bm_w)<='1'; end if;
                        if event_side_reg='1' then
                            if bid_best_index<idx then bid_best_index<=idx; end if;
                            if bid_best_index<=idx then bid_price_reg<=level_to_price(idx); bid_size_reg<=std_logic_vector(new_qty); end if;
                        else
                            if ask_best_index=-1 or ask_best_index>idx then ask_best_index<=idx; end if;
                            if ask_best_index=-1 or ask_best_index>=idx then ask_price_reg<=level_to_price(idx); ask_size_reg<=std_logic_vector(new_qty); end if;
                        end if;
                        state<=FINISH_EVENT;
                    when REDUCE_LEVEL_READ => bm_word_reg<=bm_rdata; state<=REDUCE_CALC;
                    when REDUCE_CALC =>
                        if event_type_reg="011" then red:=order_qty_read_reg; else red:=unsigned(event_qty_reg); end if;
                        if red>order_qty_read_reg then red:=order_qty_read_reg; end if;
                        reduction_reg<=red; remaining_qty_reg<=order_qty_read_reg-red; state<=REDUCE_LEVEL_WRITE;
                        -- Precompute the bitmap word with this level's bit cleared, in case the level empties.
                        bm_v:=bm_word_reg; bm_v(to_integer(record_level_reg(5 downto 0))):='0';
                        bm_word_clr_reg<=bm_v;
                        if bm_v=BM_ZERO then bm_clr_nonzero_reg<='0'; else bm_clr_nonzero_reg<='1'; end if;
                    when REDUCE_LEVEL_WRITE =>
                        idx:=to_integer(record_level_reg); new_qty:=level_q-reduction_reg;
                        -- Level emptied: update the summary bit now; the cleared word is written to
                        -- the bitmap RAM in the next state (REDUCE_ORDER or BM_SUMMARY).
                        if level_q=reduction_reg then
                            bm_clear_pending<='1';
                            bm_w:=to_integer(record_level_reg(LEVEL_INDEX_WIDTH-1 downto 6));
                            if record_meta_reg(2)='1' then bid_sum(bm_w)<=bm_clr_nonzero_reg;
                            else ask_sum(bm_w)<=bm_clr_nonzero_reg; end if;
                        else
                            bm_clear_pending<='0';
                        end if;
                        if record_meta_reg(2)='1' then
                            if idx=bid_best_index and new_qty/=0 then bid_size_reg<=std_logic_vector(new_qty); end if;
                            if level_q=reduction_reg and idx=bid_best_index then state<=BM_SUMMARY;
                            else state<=REDUCE_ORDER; end if;
                        else
                            if idx=ask_best_index and new_qty/=0 then ask_size_reg<=std_logic_vector(new_qty); end if;
                            if level_q=reduction_reg and idx=ask_best_index then state<=BM_SUMMARY;
                            else state<=REDUCE_ORDER; end if;
                        end if;
                    when REDUCE_ORDER =>
                        bm_clear_pending<='0';
                        record_qty_reg<=std_logic_vector(remaining_qty_reg);
                        if remaining_qty_reg=0 then record_meta_reg(1 downto 0)<="10"; end if;
                        state<=ORDER_WRITEBACK;
                    when ORDER_WRITEBACK => state<=FINISH_EVENT;
                    -- New best after the best level emptied. The bitmap bit was cleared in
                    -- REDUCE_LEVEL_WRITE, so the best bid is the highest set bit and the
                    -- best ask the lowest set bit of that side.
                    when BM_SUMMARY =>
                        bm_clear_pending<='0';
                        if record_meta_reg(2)='1' then
                            if bid_sum=SUM_ZERO then
                                bid_best_index<=-1; bid_price_reg<=(others=>'0'); bid_size_reg<=(others=>'0');
                                state<=REDUCE_ORDER;
                            else
                                bm_word_index<=msb_pos(bid_sum); state<=BM_WORD;
                            end if;
                        else
                            if ask_sum=SUM_ZERO then
                                ask_best_index<=-1; ask_price_reg<=(others=>'0'); ask_size_reg<=(others=>'0');
                                state<=REDUCE_ORDER;
                            else
                                bm_word_index<=lsb_pos(ask_sum); state<=BM_WORD;
                            end if;
                        end if;
                    when BM_WORD =>
                        bm_word_reg<=bm_rdata;   -- word read from the bitmap RAM at bm_word_index
                        state<=BM_BIT;
                    when BM_BIT =>
                        -- The summary bit said this word is non-zero.
                        if record_meta_reg(2)='1' then bm_b:=msb_pos(bm_word_reg); else bm_b:=lsb_pos(bm_word_reg); end if;
                        level_scan_index<=bm_word_index*64+bm_b;
                        state<=BM_READ;
                    when BM_READ => state<=BM_CAPTURE;   -- level BRAM read latency
                    when BM_CAPTURE =>
                        if record_meta_reg(2)='1' then
                            bid_best_index<=level_scan_index; bid_price_reg<=level_to_price(level_scan_index); bid_size_reg<=std_logic_vector(level_q);
                        else
                            ask_best_index<=level_scan_index; ask_price_reg<=level_to_price(level_scan_index); ask_size_reg<=std_logic_vector(level_q);
                        end if;
                        state<=REDUCE_ORDER;
                    when FINISH_EVENT => done_reg<='1'; ready_reg<='1'; state<=IDLE;
                end case;
            end if;
        end if;
    end process;
end RTL;
