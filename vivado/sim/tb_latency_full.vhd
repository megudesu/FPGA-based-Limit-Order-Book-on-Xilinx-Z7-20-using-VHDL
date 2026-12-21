library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;
use STD.TEXTIO.ALL;
use STD.ENV.ALL;

-- Full-file replay: streams every 16-byte record of message_preprocessed.bin as two
-- back-to-back 64-bit beats (like the AXI DMA) through the stream adapter, parser,
-- OrderBookDDR and LatencyRecorder. Writes:
--   sim_events.csv : per update_done: index, dbg_latency, error, best bid/ask + sizes
--   sim_log.csv    : the recorder's per-event log, read back over AXI4-Lite
--   sim_stats.txt  : the recorder's registers
entity tb_latency_full is
    generic (
        G_INPUT_FILE : string  := "testdata/message_preprocessed.bin";
        G_OUT_DIR    : string  := "sim/xsim_latency";
        G_MAX_EVENTS : natural := 65536
    );
end tb_latency_full;

architecture sim of tb_latency_full is
    constant CLK_PERIOD : time := 9 ns;
    type byte_file_t is file of character;

    signal clk : std_logic := '0';
    signal rst : std_logic := '1';
    signal aresetn : std_logic;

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
    signal dbg_latency : std_logic_vector(15 downto 0);
    signal dbg_event_start, dbg_event_error : std_logic;

    signal awaddr, araddr : std_logic_vector(18 downto 0) := (others => '0');
    signal awvalid, wvalid, bready, arvalid, rready : std_logic := '0';
    signal awready, wready, bvalid, arready, rvalid : std_logic;
    signal wdata, rdata : std_logic_vector(31 downto 0);
    signal wstrb : std_logic_vector(3 downto 0) := "1111";
    signal bresp, rresp : std_logic_vector(1 downto 0);

    signal sent_count, done_count : natural := 0;
    signal sending_done : boolean := false;
begin
    clk <= not clk after CLK_PERIOD / 2;
    aresetn <= not rst;

    adapter : entity work.AxiStreamEventAdapter
        port map (clk => clk, rst => rst, s_axis_tdata => mm2s_tdata, s_axis_tvalid => mm2s_tvalid,
                  s_axis_tready => mm2s_tready, parser_event => parser_event,
                  parser_valid => parser_event_valid, parser_ready => parser_input_ready);

    parser : entity work.FeedParserDDR
        port map (clk => clk, rst => rst, in_event => parser_event, event_valid => parser_event_valid,
                  input_ready => parser_input_ready, parsed_valid => parsed_valid, parsed_ready => parsed_ready,
                  parsed_type => parsed_type, parsed_side => parsed_side, parsed_order_id => parsed_order_id,
                  parsed_quantity => parsed_quantity, parsed_price => parsed_price);

    book : entity work.OrderBookDDR
        port map (clk => clk, rst => rst, parsed_valid => parsed_valid, parsed_type => parsed_type,
                  parsed_side => parsed_side, parsed_order_id => parsed_order_id,
                  parsed_quantity => parsed_quantity, parsed_price => parsed_price,
                  event_ready => book_ready, best_bid => best_bid, best_bid_size => best_bid_size,
                  best_ask => best_ask, best_ask_size => best_ask_size, book_valid => book_valid,
                  update_done => update_done, event_error => event_error,
                  dbg_state => open, dbg_state_change => open, dbg_event_start => dbg_event_start,
                  dbg_event_index => open, dbg_latency => dbg_latency, dbg_cycle => open,
                  dbg_event_type => open, dbg_event_side => open, dbg_order_id => open,
                  dbg_quantity => open, dbg_price => open, dbg_level => open,
                  dbg_probe_count => open, dbg_path => open, dbg_event_error => dbg_event_error);
    parsed_ready <= book_ready;

    recorder : entity work.LatencyRecorder
        port map (s_axi_aclk => clk, s_axi_aresetn => aresetn,
                  event_start => dbg_event_start, event_done => update_done, event_latency => dbg_latency,
                  s_axi_awaddr => awaddr, s_axi_awprot => "000", s_axi_awvalid => awvalid, s_axi_awready => awready,
                  s_axi_wdata => wdata, s_axi_wstrb => wstrb, s_axi_wvalid => wvalid, s_axi_wready => wready,
                  s_axi_bresp => bresp, s_axi_bvalid => bvalid, s_axi_bready => bready,
                  s_axi_araddr => araddr, s_axi_arprot => "000", s_axi_arvalid => arvalid, s_axi_arready => arready,
                  s_axi_rdata => rdata, s_axi_rresp => rresp, s_axi_rvalid => rvalid, s_axi_rready => rready);

    -- DMA-like source: tvalid stays high while records remain; each beat advances on tready.
    stimulus : process
        file input_file : byte_file_t;
        variable status : file_open_status;
        variable ch : character;
        variable w : std_logic_vector(127 downto 0);
        variable n : natural := 0;
        variable complete : boolean;
    begin
        file_open(status, input_file, G_INPUT_FILE, read_mode);
        assert status = open_ok report "Cannot open " & G_INPUT_FILE severity failure;
        wait for 8 * CLK_PERIOD;
        wait until falling_edge(clk);
        rst <= '0';
        wait until book_valid = '1';
        wait until falling_edge(clk);
        while n < G_MAX_EVENTS and not endfile(input_file) loop
            complete := true;
            for b in 0 to 15 loop
                if endfile(input_file) then complete := false; exit; end if;
                read(input_file, ch);
                w(b*8+7 downto b*8) := std_logic_vector(to_unsigned(character'pos(ch), 8));
            end loop;
            exit when not complete;
            mm2s_tdata <= w(63 downto 0);
            mm2s_tvalid <= '1';
            loop wait until rising_edge(clk); exit when mm2s_tready = '1'; end loop;
            mm2s_tdata <= w(127 downto 64);
            loop wait until rising_edge(clk); exit when mm2s_tready = '1'; end loop;
            n := n + 1;
            sent_count <= n;
        end loop;
        mm2s_tvalid <= '0';
        file_close(input_file);
        sending_done <= true;
        wait;
    end process;

    monitor : process(clk)
        file out_f : text;
        variable l : line;
        variable opened : boolean := false;
    begin
        if rising_edge(clk) then
            if not opened then
                file_open(out_f, G_OUT_DIR & "/sim_events.csv", write_mode);
                write(l, string'("index,latency_cycles,error,best_bid,best_bid_size,best_ask,best_ask_size"));
                writeline(out_f, l);
                opened := true;
            end if;
            if update_done = '1' then
                write(l, done_count); write(l, ',');
                write(l, to_integer(unsigned(dbg_latency))); write(l, ',');
                write(l, std_logic'image(dbg_event_error)(2)); write(l, ',');
                write(l, to_integer(unsigned(best_bid))); write(l, ',');
                write(l, to_integer(unsigned(best_bid_size))); write(l, ',');
                write(l, to_integer(unsigned(best_ask))); write(l, ',');
                write(l, to_integer(unsigned(best_ask_size)));
                writeline(out_f, l);
                done_count <= done_count + 1;
            end if;
        end if;
    end process;

    -- Debug: if the AXI read-back stalls, show the handshake signals, then stop.
    watchdog : process
    begin
        wait until sending_done;
        for k in 1 to 40 loop
            for i in 1 to 100000 loop wait until rising_edge(clk); end loop;
            report "watchdog: done=" & integer'image(done_count) & "/" & integer'image(sent_count) &
                   " arvalid=" & std_logic'image(arvalid) & " arready=" & std_logic'image(arready) &
                   " rvalid=" & std_logic'image(rvalid) & " rready=" & std_logic'image(rready) &
                   " awvalid=" & std_logic'image(awvalid) & " awready=" & std_logic'image(awready) &
                   " bvalid=" & std_logic'image(bvalid) severity note;
        end loop;
        report "watchdog: simulation did not finish" severity failure;
        wait;
    end process;

    axi_master : process
        file log_f, stat_f : text;
        variable l : line;
        variable v : unsigned(31 downto 0);
        variable count : natural;

        procedure axi_read(addr : natural; data : out unsigned(31 downto 0)) is
        begin
            araddr <= std_logic_vector(to_unsigned(addr, 19));
            arvalid <= '1'; rready <= '1';
            loop wait until rising_edge(clk); exit when arready = '1'; end loop;
            arvalid <= '0';
            loop wait until rising_edge(clk); exit when rvalid = '1'; end loop;
            data := unsigned(rdata);
            rready <= '0';
        end procedure;

        procedure axi_write(addr : natural; data : std_logic_vector(31 downto 0)) is
        begin
            awaddr <= std_logic_vector(to_unsigned(addr, 19)); wdata <= data;
            awvalid <= '1'; wvalid <= '1'; bready <= '1';
            loop wait until rising_edge(clk); exit when awready = '1'; end loop;
            awvalid <= '0'; wvalid <= '0';
            loop wait until rising_edge(clk); exit when bvalid = '1'; end loop;
            bready <= '0';
        end procedure;

        procedure put(name : string; addr : natural) is
            variable x : unsigned(31 downto 0);
        begin
            axi_read(addr, x);
            write(l, name & "=" & integer'image(to_integer(x(30 downto 0))) &
                     " (0x" & to_hstring(std_logic_vector(x)) & ")");
            writeline(stat_f, l);
        end procedure;
    begin
        wait until rst = '0';
        loop
            wait until rising_edge(clk);
            exit when sending_done and done_count = sent_count and sent_count > 0;
        end loop;
        for i in 1 to 20 loop wait until rising_edge(clk); end loop;
        report "axi_master: all " & integer'image(done_count) & " events done, reading the recorder" severity note;

        file_open(stat_f, G_OUT_DIR & "/sim_stats.txt", write_mode);
        put("ID", 16#00#); put("COUNT", 16#04#); put("SUM_LO", 16#08#); put("SUM_HI", 16#0C#);
        put("MAX", 16#10#); put("MIN", 16#14#); put("FIRST", 16#18#); put("LAST", 16#1C#);
        put("OVERFLOW", 16#20#); put("DEPTH", 16#24#);
        write(l, string'("SENT=") & integer'image(sent_count) & " DONE=" & integer'image(done_count));
        writeline(stat_f, l);

        axi_read(16#04#, v);
        count := to_integer(v);
        report "axi_master: registers read, COUNT=" & integer'image(count) severity note;
        file_open(log_f, G_OUT_DIR & "/sim_log.csv", write_mode);
        write(l, string'("index,latency_cycles")); writeline(log_f, l);
        for i in 0 to count - 1 loop
            axi_read(16#40000# + 4 * i, v);
            write(l, i); write(l, ','); write(l, to_integer(v)); writeline(log_f, l);
        end loop;
        file_close(log_f);

        axi_write(16#28#, x"00000001");      -- CONTROL: clear
        put("COUNT_AFTER_CLEAR", 16#04#);
        file_close(stat_f);

        report "tb_latency_full: " & integer'image(sent_count) & " events sent, " &
               integer'image(done_count) & " update_done, " & integer'image(count) & " log entries read"
               severity note;
        finish;
    end process;
end architecture sim;

