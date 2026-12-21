library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

-- On-chip latency recorder for OrderBookDDR, read by the PS over AXI4-Lite.
-- Every update_done pulse records the book's dbg_latency (cycles from the book
-- accepting the event to update_done) into a per-event log and running stats,
-- so avg/p95/p99/max cover every event of a replay, not an ILA window.
--
-- Register map (byte offsets from the base address):
--   0x00 ID         0x4C415431 ("LAT1")
--   0x04 COUNT      events recorded since reset / clear
--   0x08 SUM_LO     sum of latencies in cycles, bits 31:0
--   0x0C SUM_HI     sum of latencies in cycles, bits 63:32
--   0x10 MAX        largest latency (cycles)
--   0x14 MIN        smallest latency (cycles); 0xFFFFFFFF before the first event
--   0x18 FIRST      cycle stamp of the first accepted event
--   0x1C LAST       cycle stamp of the last update_done
--   0x20 OVERFLOW   events that did not fit in the log
--   0x24 DEPTH      log depth (entries)
--   0x28 CONTROL    write bit 0 = 1 to clear the stats and the log write pointer
--   0x2C CYCLE      free-running cycle counter (live)
--   0x40000 + 4*i   LOG[i]: latency of event i in cycles (bits 15:0)
entity LatencyRecorder is
    generic (
        LOG_DEPTH : positive := 65536   -- power of two, at most 65536
    );
    port (
        s_axi_aclk    : in  std_logic;
        s_axi_aresetn : in  std_logic;

        -- From OrderBookDDR (same clock)
        event_start   : in  std_logic;                      -- dbg_event_start
        event_done    : in  std_logic;                      -- update_done
        event_latency : in  std_logic_vector(15 downto 0);  -- dbg_latency

        -- AXI4-Lite slave
        s_axi_awaddr  : in  std_logic_vector(18 downto 0);
        s_axi_awprot  : in  std_logic_vector(2 downto 0);
        s_axi_awvalid : in  std_logic;
        s_axi_awready : out std_logic;
        s_axi_wdata   : in  std_logic_vector(31 downto 0);
        s_axi_wstrb   : in  std_logic_vector(3 downto 0);
        s_axi_wvalid  : in  std_logic;
        s_axi_wready  : out std_logic;
        s_axi_bresp   : out std_logic_vector(1 downto 0);
        s_axi_bvalid  : out std_logic;
        s_axi_bready  : in  std_logic;
        s_axi_araddr  : in  std_logic_vector(18 downto 0);
        s_axi_arprot  : in  std_logic_vector(2 downto 0);
        s_axi_arvalid : in  std_logic;
        s_axi_arready : out std_logic;
        s_axi_rdata   : out std_logic_vector(31 downto 0);
        s_axi_rresp   : out std_logic_vector(1 downto 0);
        s_axi_rvalid  : out std_logic;
        s_axi_rready  : in  std_logic
    );

    attribute X_INTERFACE_INFO : string;
    attribute X_INTERFACE_PARAMETER : string;
    attribute X_INTERFACE_INFO of s_axi_aclk : signal is "xilinx.com:signal:clock:1.0 s_axi_aclk CLK";
    attribute X_INTERFACE_PARAMETER of s_axi_aclk : signal is "ASSOCIATED_BUSIF S_AXI, ASSOCIATED_RESET s_axi_aresetn";
    attribute X_INTERFACE_INFO of s_axi_aresetn : signal is "xilinx.com:signal:reset:1.0 s_axi_aresetn RST";
    attribute X_INTERFACE_PARAMETER of s_axi_aresetn : signal is "POLARITY ACTIVE_LOW";
    attribute X_INTERFACE_INFO of s_axi_awaddr  : signal is "xilinx.com:interface:aximm:1.0 S_AXI AWADDR";
    attribute X_INTERFACE_PARAMETER of s_axi_awaddr : signal is "XIL_INTERFACENAME S_AXI, PROTOCOL AXI4LITE, DATA_WIDTH 32";
    attribute X_INTERFACE_INFO of s_axi_awprot  : signal is "xilinx.com:interface:aximm:1.0 S_AXI AWPROT";
    attribute X_INTERFACE_INFO of s_axi_awvalid : signal is "xilinx.com:interface:aximm:1.0 S_AXI AWVALID";
    attribute X_INTERFACE_INFO of s_axi_awready : signal is "xilinx.com:interface:aximm:1.0 S_AXI AWREADY";
    attribute X_INTERFACE_INFO of s_axi_wdata   : signal is "xilinx.com:interface:aximm:1.0 S_AXI WDATA";
    attribute X_INTERFACE_INFO of s_axi_wstrb   : signal is "xilinx.com:interface:aximm:1.0 S_AXI WSTRB";
    attribute X_INTERFACE_INFO of s_axi_wvalid  : signal is "xilinx.com:interface:aximm:1.0 S_AXI WVALID";
    attribute X_INTERFACE_INFO of s_axi_wready  : signal is "xilinx.com:interface:aximm:1.0 S_AXI WREADY";
    attribute X_INTERFACE_INFO of s_axi_bresp   : signal is "xilinx.com:interface:aximm:1.0 S_AXI BRESP";
    attribute X_INTERFACE_INFO of s_axi_bvalid  : signal is "xilinx.com:interface:aximm:1.0 S_AXI BVALID";
    attribute X_INTERFACE_INFO of s_axi_bready  : signal is "xilinx.com:interface:aximm:1.0 S_AXI BREADY";
    attribute X_INTERFACE_INFO of s_axi_araddr  : signal is "xilinx.com:interface:aximm:1.0 S_AXI ARADDR";
    attribute X_INTERFACE_INFO of s_axi_arprot  : signal is "xilinx.com:interface:aximm:1.0 S_AXI ARPROT";
    attribute X_INTERFACE_INFO of s_axi_arvalid : signal is "xilinx.com:interface:aximm:1.0 S_AXI ARVALID";
    attribute X_INTERFACE_INFO of s_axi_arready : signal is "xilinx.com:interface:aximm:1.0 S_AXI ARREADY";
    attribute X_INTERFACE_INFO of s_axi_rdata   : signal is "xilinx.com:interface:aximm:1.0 S_AXI RDATA";
    attribute X_INTERFACE_INFO of s_axi_rresp   : signal is "xilinx.com:interface:aximm:1.0 S_AXI RRESP";
    attribute X_INTERFACE_INFO of s_axi_rvalid  : signal is "xilinx.com:interface:aximm:1.0 S_AXI RVALID";
    attribute X_INTERFACE_INFO of s_axi_rready  : signal is "xilinx.com:interface:aximm:1.0 S_AXI RREADY";
end LatencyRecorder;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        architecture RTL of LatencyRecorder is
    constant ID_VALUE : std_logic_vector(31 downto 0) := x"4C415431";

    signal rst : std_logic;

    -- statistics
    signal count_reg, max_reg, first_reg, last_reg, overflow_reg, cycle_reg : unsigned(31 downto 0) := (others=>'0');
    signal min_reg : unsigned(31 downto 0) := (others=>'1');
    signal sum_reg : unsigned(63 downto 0) := (others=>'0');
    signal first_seen : std_logic := '0';
    signal clear_req : std_logic := '0';

    -- per-event log (simple dual-port block RAM)
    type log_t is array (0 to LOG_DEPTH-1) of std_logic_vector(15 downto 0);
    signal log_mem : log_t;
    attribute ram_style : string;
    attribute ram_style of log_mem : signal is "block";
    signal wr_ptr : natural range 0 to LOG_DEPTH := 0;
    signal log_we : std_logic;
    signal log_rd_idx : natural range 0 to LOG_DEPTH-1 := 0;
    signal log_q : std_logic_vector(15 downto 0) := (others=>'0');

    -- AXI4-Lite
    signal aw_ready_reg, bvalid_reg : std_logic := '0';
    signal rvalid_reg, ar_busy : std_logic := '0';
    signal rd_stage : natural range 0 to 2 := 0;
    signal rd_addr_reg : std_logic_vector(18 downto 0) := (others=>'0');
    signal rdata_reg : std_logic_vector(31 downto 0) := (others=>'0');
begin
    rst <= not s_axi_aresetn;

    ---------------------------------------------------------------------------
    -- Recording
    ---------------------------------------------------------------------------
    log_we <= '1' when event_done = '1' and wr_ptr < LOG_DEPTH else '0';

    log_write : process(s_axi_aclk)
    begin
        if rising_edge(s_axi_aclk) then
            if log_we = '1' then
                log_mem(wr_ptr) <= event_latency;
            end if;
        end if;
    end process;

    log_read : process(s_axi_aclk)
    begin
        if rising_edge(s_axi_aclk) then
            log_q <= log_mem(log_rd_idx);
        end if;
    end process;

    record_stats : process(s_axi_aclk)
        variable lat : unsigned(31 downto 0);
    begin
        if rising_edge(s_axi_aclk) then
            if rst = '1' then
                cycle_reg <= (others=>'0');
            else
                cycle_reg <= cycle_reg + 1;
            end if;

            if rst = '1' or clear_req = '1' then
                count_reg <= (others=>'0'); sum_reg <= (others=>'0');
                max_reg <= (others=>'0'); min_reg <= (others=>'1');
                first_reg <= (others=>'0'); last_reg <= (others=>'0');
                overflow_reg <= (others=>'0'); first_seen <= '0'; wr_ptr <= 0;
            else
                if event_start = '1' and first_seen = '0' then
                    first_reg <= cycle_reg; first_seen <= '1';
                end if;
                if event_done = '1' then
                    lat := resize(unsigned(event_latency), 32);
                    count_reg <= count_reg + 1;
                    sum_reg <= sum_reg + lat;
                    if lat > max_reg then max_reg <= lat; end if;
                    if lat < min_reg then min_reg <= lat; end if;
                    last_reg <= cycle_reg;
                    if wr_ptr < LOG_DEPTH then
                        wr_ptr <= wr_ptr + 1;
                    else
                        overflow_reg <= overflow_reg + 1;
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- AXI4-Lite write: only CONTROL is writable; every write gets OKAY.
    ---------------------------------------------------------------------------
    s_axi_awready <= aw_ready_reg;
    s_axi_wready  <= aw_ready_reg;
    s_axi_bvalid  <= bvalid_reg;
    s_axi_bresp   <= "00";

    axi_write : process(s_axi_aclk)
    begin
        if rising_edge(s_axi_aclk) then
            clear_req <= '0';
            if rst = '1' then
                aw_ready_reg <= '0'; bvalid_reg <= '0';
            else
                if aw_ready_reg = '0' and s_axi_awvalid = '1' and s_axi_wvalid = '1' and bvalid_reg = '0' then
                    aw_ready_reg <= '1';
                else
                    aw_ready_reg <= '0';
                end if;

                if aw_ready_reg = '1' and s_axi_awvalid = '1' and s_axi_wvalid = '1' then
                    if s_axi_awaddr(18) = '0' and s_axi_awaddr(7 downto 2) = "001010"   -- 0x28 CONTROL
                       and s_axi_wstrb(0) = '1' and s_axi_wdata(0) = '1' then
                        clear_req <= '1';
                    end if;
                    bvalid_reg <= '1';
                elsif bvalid_reg = '1' and s_axi_bready = '1' then
                    bvalid_reg <= '0';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- AXI4-Lite read: 2-cycle pipeline so log reads can use the BRAM output register.
    ---------------------------------------------------------------------------
    s_axi_arready <= not ar_busy;
    s_axi_rvalid  <= rvalid_reg;
    s_axi_rdata   <= rdata_reg;
    s_axi_rresp   <= "00";

    axi_read : process(s_axi_aclk)
        variable sel : std_logic_vector(31 downto 0);
    begin
        if rising_edge(s_axi_aclk) then
            if rst = '1' then
                ar_busy <= '0'; rvalid_reg <= '0'; rd_stage <= 0;
            else
                if ar_busy = '0' and s_axi_arvalid = '1' then
                    ar_busy <= '1';
                    rd_addr_reg <= s_axi_araddr;
                    log_rd_idx <= to_integer(unsigned(s_axi_araddr(17 downto 2))) mod LOG_DEPTH;
                    rd_stage <= 1;
                elsif rd_stage = 1 then
                    rd_stage <= 2;                 -- log_q is loaded on this edge
                elsif rd_stage = 2 then
                    if rd_addr_reg(18) = '1' then
                        sel := x"0000" & log_q;
                    else
                        case rd_addr_reg(7 downto 2) is
                            when "000000" => sel := ID_VALUE;
                            when "000001" => sel := std_logic_vector(count_reg);
                            when "000010" => sel := std_logic_vector(sum_reg(31 downto 0));
                            when "000011" => sel := std_logic_vector(sum_reg(63 downto 32));
                            when "000100" => sel := std_logic_vector(max_reg);
                            when "000101" => sel := std_logic_vector(min_reg);
                            when "000110" => sel := std_logic_vector(first_reg);
                            when "000111" => sel := std_logic_vector(last_reg);
                            when "001000" => sel := std_logic_vector(overflow_reg);
                            when "001001" => sel := std_logic_vector(to_unsigned(LOG_DEPTH, 32));
                            when "001011" => sel := std_logic_vector(cycle_reg);
                            when others   => sel := (others=>'0');
                        end case;
                    end if;
                    rdata_reg <= sel;
                    rvalid_reg <= '1';
                    rd_stage <= 0;
                elsif rvalid_reg = '1' and s_axi_rready = '1' then
                    rvalid_reg <= '0';
                    ar_busy <= '0';
                end if;
            end if;
        end if;
    end process;
end RTL;
