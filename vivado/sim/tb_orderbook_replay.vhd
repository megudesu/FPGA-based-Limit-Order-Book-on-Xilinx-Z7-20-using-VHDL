library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;
use STD.TEXTIO.ALL;
use STD.ENV.ALL;

-- Simulation-only replay harness for the packed UART/DDR event format.
-- It reads the same little-endian 16-byte records as the board loader and
-- sends the two 64-bit MM2S beats through the stream adapter, parser and book.
entity tb_orderbook_replay is
    generic (
        G_INPUT_FILE : string  := "testdata/message_preprocessed.bin";
        G_MAX_EVENTS : natural := 64
    );
end tb_orderbook_replay;

architecture sim of tb_orderbook_replay is
    constant CLK_PERIOD : time := 9 ns;
    type byte_file_t is file of character;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';

    signal mm2s_tdata  : std_logic_vector(63 downto 0) := (others => '0');
    signal mm2s_tvalid : std_logic := '0';
    signal mm2s_tready : std_logic;
    signal parser_event : std_logic_vector(127 downto 0);
    signal parser_event_valid, parser_input_ready : std_logic;

    signal parsed_valid, parsed_ready : std_logic;
    signal parsed_type : std_logic_vector(2 downto 0);
    signal parsed_side : std_logic;
    signal parsed_order_id, parsed_quantity, parsed_price : std_logic_vector(31 downto 0);

    signal book_ready, book_valid, update_done, event_error : std_logic;
    signal best_bid, best_bid_size, best_ask, best_ask_size : std_logic_vector(31 downto 0);

    signal cycle_count : unsigned(63 downto 0) := (others => '0');
    signal sim_event_index : natural := 0;
    signal sim_event_word : std_logic_vector(127 downto 0) := (others => '0');
    signal sim_latency_cycles : unsigned(31 downto 0) := (others => '0');
    signal sim_event_error_seen : std_logic := '0';
    signal sim_completed_events : natural := 0;

begin
    clk <= not clk after CLK_PERIOD / 2;

    cycle_counter : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                cycle_count <= (others => '0');
            else
                cycle_count <= cycle_count + 1;
            end if;
        end if;
    end process;

    stream_adapter : entity work.AxiStreamEventAdapter
        port map (
            clk           => clk,
            rst           => rst,
            s_axis_tdata   => mm2s_tdata,
            s_axis_tvalid  => mm2s_tvalid,
            s_axis_tready  => mm2s_tready,
            parser_event   => parser_event,
            parser_valid   => parser_event_valid,
            parser_ready   => parser_input_ready
        );

    feed_parser : entity work.FeedParserDDR
        port map (
            clk             => clk,
            rst             => rst,
            in_event        => parser_event,
            event_valid     => parser_event_valid,
            input_ready     => parser_input_ready,
            parsed_valid    => parsed_valid,
            parsed_ready    => parsed_ready,
            parsed_type     => parsed_type,
            parsed_side     => parsed_side,
            parsed_order_id => parsed_order_id,
            parsed_quantity => parsed_quantity,
            parsed_price    => parsed_price
        );

    order_book : entity work.OrderBookDDR
        port map (
            clk             => clk,
            rst             => rst,
            parsed_valid    => parsed_valid,
            parsed_type     => parsed_type,
            parsed_side     => parsed_side,
            parsed_order_id => parsed_order_id,
            parsed_quantity => parsed_quantity,
            parsed_price    => parsed_price,
            event_ready     => book_ready,
            best_bid        => best_bid,
            best_bid_size   => best_bid_size,
            best_ask        => best_ask,
            best_ask_size   => best_ask_size,
            book_valid      => book_valid,
            update_done     => update_done,
            event_error     => event_error
        );

    parsed_ready <= book_ready;

    replay : process
        file input_file : byte_file_t;
        variable open_status : file_open_status;
        variable byte_value : character;
        variable event_word : std_logic_vector(127 downto 0);
        variable complete_record : boolean;
        variable first_beat_cycle, second_beat_cycle : unsigned(63 downto 0);
        variable event_start_cycle : unsigned(63 downto 0);
        variable error_seen : boolean;
        variable events_sent, errors_seen : natural := 0;

        procedure send_stream_beat(
            constant beat_data : in std_logic_vector(63 downto 0);
            variable handshake_cycle : out unsigned(63 downto 0)
        ) is
        begin
            mm2s_tdata <= beat_data;
            mm2s_tvalid <= '1';
            loop
                wait until rising_edge(clk);
                exit when mm2s_tready = '1';
            end loop;
            handshake_cycle := cycle_count;
            mm2s_tvalid <= '0';
            wait until falling_edge(clk);
        end procedure;
    begin
        file_open(open_status, input_file, G_INPUT_FILE, read_mode);
        assert open_status = open_ok
            report "Cannot open packed event file: " & G_INPUT_FILE
            severity failure;

        wait for 8 * CLK_PERIOD;
        wait until falling_edge(clk);
        rst <= '0';
        wait until book_valid = '1';

        while events_sent < G_MAX_EVENTS and not endfile(input_file) loop
            event_word := (others => '0');
            complete_record := true;
            for byte_index in 0 to 15 loop
                if endfile(input_file) then
                    complete_record := false;
                    exit;
                end if;
                read(input_file, byte_value);
                event_word(byte_index * 8 + 7 downto byte_index * 8) :=
                    std_logic_vector(to_unsigned(character'pos(byte_value), 8));
            end loop;

            exit when not complete_record;

            sim_event_index <= events_sent + 1;
            sim_event_word <= event_word;
            sim_event_error_seen <= '0';
            sim_latency_cycles <= (others => '0');

            send_stream_beat(event_word(63 downto 0), first_beat_cycle);
            event_start_cycle := first_beat_cycle;
            send_stream_beat(event_word(127 downto 64), second_beat_cycle);

            error_seen := false;
            loop
                wait until rising_edge(clk);
                if event_error = '1' then
                    error_seen := true;
                end if;
                exit when update_done = '1';
            end loop;

            if error_seen then
                errors_seen := errors_seen + 1;
                sim_event_error_seen <= '1';
            end if;
            assert best_bid_size(31) = '0' and best_ask_size(31) = '0'
                report "Top-of-book quantity underflowed"
                severity error;
            sim_latency_cycles <= resize(cycle_count - event_start_cycle, sim_latency_cycles'length);
            events_sent := events_sent + 1;
            sim_completed_events <= events_sent;

            report "event=" & integer'image(events_sent) &
                   " type=" & integer'image(to_integer(unsigned(event_word(127 downto 125)))) &
                   " id=" & integer'image(to_integer(unsigned(event_word(123 downto 92)))) &
                   " qty=" & integer'image(to_integer(unsigned(event_word(91 downto 60)))) &
                   " price_x10000=" & integer'image(to_integer(unsigned(event_word(59 downto 28)))) &
                   " latency_cycles=" & integer'image(to_integer(resize(cycle_count - event_start_cycle, 31))) &
                   " error=" & boolean'image(error_seen) &
                   " bid=" & integer'image(to_integer(unsigned(best_bid))) &
                   " bid_qty=" & integer'image(to_integer(unsigned(best_bid_size))) &
                   " ask=" & integer'image(to_integer(unsigned(best_ask))) &
                   " ask_qty=" & integer'image(to_integer(unsigned(best_ask_size)))
                   severity note;

            wait until falling_edge(clk);
        end loop;

        file_close(input_file);
        report "Replay finished: " & integer'image(events_sent) &
               " events, " & integer'image(errors_seen) & " event errors"
               severity note;
        stop;
        wait;
    end process;
end architecture sim;

