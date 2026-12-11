-- Copyright (c) 2026 Vector Informatik GmbH

-- Permission is hereby granted, free of charge, to any person obtaining
-- a copy of this software and associated documentation files (the
-- "Software"), to deal in the Software without restriction, including
-- without limitation the rights to use, copy, modify, merge, publish,
-- distribute, sublicense, and/or sell copies of the Software, and to
-- permit persons to whom the Software is furnished to do so, subject to
-- the following conditions:

-- The above copyright notice and this permission notice shall be
-- included in all copies or substantial portions of the Software.

-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
-- EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
-- MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
-- NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
-- LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
-- OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
-- WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

-- eth_cmp.vhd
-- CMP block on the Ethernet MAC (chain MAC -> CMP), ported from the generic CMP function block cmp_gfb:
-- exchanges opaque CMP Vendor Data records between the application and a CMP data sink (CANoe) over raw
-- Ethernet (EtherType 0x99FE). Instead of its own GMII logic the block sits at the client port of eth_mac
-- (Rx stream with t_eth_meta, Tx send job + data stream; eth_mac does preamble/SFD, FCS, MAC filter,
-- source MAC, padding and inter-frame gap).
-- The application sees one 32-bit record FIFO per direction (record format: eth_cmp_pkg), configuration
-- and status, all in the application clock domain i_clk, identical to cmp_gfb. Everything else runs in
-- i_eth_clk (125 MHz, the clock of eth_mac).
--   TX : records -> Captured Data Messages (Payload Type 0xFF), optional accumulation, gated by
--        Data Sink Ready (i_wait_for_data_sink_ready). Without permission records are discarded.
--        Frames go to g_dst_mac; the source MAC is the own MAC of eth_mac.
--   RX : Transmit Data Messages (Payload Type 0xFF, own VendorId) -> records; only complete records
--        become visible. Data Sink Ready (control message DSR_CTRL_MSG) retriggers the watchdog.
--        Accepted are frames that pass the MAC filter of eth_mac (own MAC of eth_mac or broadcast).
-- Resets: i_rst (any width >= 1 i_clk cycle) clears both FIFOs; the application must restart its records.
--         i_eth_rst resets the Ethernet side but keeps both FIFOs and the record framing intact; reset
--         eth_mac together with it. i_eth_rst is synchronised to i_eth_clk (s_eth_rst) and then used as
--         asynchronous reset (the builder evaluates it synchronously, see eth_cmp_tx_builder).
--         The crossing registers are named s_cdc_*_meta / s_cdc_*_hold (SDC false paths).
-- g_mtu: set it to the g_mtu of eth_mac. RX accepts CMP messages up to g_mtu bytes (staging ring size is
-- derived from it); TX frames stay at most min(g_mtu, 1500) bytes (i_max_frame_bytes is clamped to it).
-- g_use_link: true (default) = a low i_link_up clears Data Sink Ready and restarts the watchdog (link down
-- stops the data sink at once). false = i_link_up is ignored and only the Data Sink Ready timeout ends the
-- permission; use it where the link input is not usable (e.g. the PHY link pin of the VT5838 reads low
-- although the link is up).
-- Differences to cmp_gfb: no GMII ports and no g_src_mac (own MAC and MAC filter are in eth_mac), Rx/Tx
-- client ports of eth_mac instead, generic g_mtu, o_tx_frame pulses when the last byte of the frame is
-- handed to eth_mac (cmp_gfb: after the FCS).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.eth_cmp_pkg.all;

entity eth_cmp is
    generic (
        g_dst_mac        : std_logic_vector(47 downto 0) := x"FFFFFFFFFFFF";  -- destination of all frames
        g_vendor_id      : std_logic_vector(15 downto 0) := x"002D";
        g_device_id      : std_logic_vector(15 downto 0) := x"5838";
        g_stream_id      : std_logic_vector(7 downto 0)  := x"01";
        g_mtu            : positive                      := c_default_mtu;    -- as g_mtu of eth_mac, >= 64
        g_use_link       : boolean                       := true              -- true: i_link_up = '0' clears Data Sink Ready
    );
    port (
        -- application clock domain
        i_clk                        : in  std_logic;
        i_rst                        : in  std_logic;
        -- Ethernet clock (125 MHz, clock of eth_mac)
        i_eth_clk                    : in  std_logic;
        i_eth_rst                    : in  std_logic;
        -- Rx client of eth_mac
        i_mac_rx_data                : in  t_byte;
        i_mac_rx_valid               : in  std_logic;
        i_mac_rx_last                : in  std_logic;
        i_mac_rx_error               : in  std_logic;
        i_mac_rx_meta                : in  t_eth_meta;
        -- Tx client of eth_mac: send job
        o_mac_tx_req_valid           : out std_logic;
        i_mac_tx_req_ready           : in  std_logic;
        o_mac_tx_req_meta            : out t_eth_tx_meta;
        o_mac_tx_req_len             : out std_logic_vector(15 downto 0);
        -- Tx client of eth_mac: data
        o_mac_tx_data                : out t_byte;
        o_mac_tx_valid               : out std_logic;
        o_mac_tx_last                : out std_logic;
        i_mac_tx_ready               : in  std_logic;
        -- aborts of eth_mac (o_tx_req_reject, o_tx_underrun; optional)
        i_mac_tx_req_reject          : in  std_logic := '0';
        i_mac_tx_underrun            : in  std_logic := '0';
        i_link_up                    : in  std_logic := '1';
        -- TX records (application -> CMP), FIFO size from eth_cmp_cfg_pkg
        i_tx                         : in  t_rec_tx_m2s;
        o_tx                         : out t_rec_tx_s2m;
        -- RX records (CMP -> application)
        o_rx                         : out t_rec_rx_m2s;
        i_rx                         : in  t_rec_rx_s2m;
        -- configuration
        i_wait_for_data_sink_ready   : in  std_logic := '1';
        i_data_sink_ready_timeout_us : in  std_logic_vector(31 downto 0) := std_logic_vector(to_unsigned(3_000_000, 32));
        i_accumulation_enable        : in  std_logic := '1';
        i_accumulation_timeout_us    : in  std_logic_vector(31 downto 0) := std_logic_vector(to_unsigned(1000, 32));
        i_max_frame_bytes            : in  std_logic_vector(10 downto 0) := std_logic_vector(to_unsigned(1500, 11));
        i_clear_status               : in  std_logic := '0';
        -- status
        o_data_sink_ready            : out std_logic;
        o_tx_oversize                : out std_logic;
        o_rx_overflow                : out std_logic;
        o_tx_dropped_count           : out std_logic_vector(31 downto 0);
        o_tx_oversize_count          : out std_logic_vector(31 downto 0);
        o_rx_dropped_count           : out std_logic_vector(31 downto 0);
        o_rx_frame_err_count         : out std_logic_vector(31 downto 0);
        o_tx_frame                   : out std_logic;   -- event pulses (1 i_clk cycle)
        o_rx_frame                   : out std_logic;
        o_rx_err                     : out std_logic
    );
end entity eth_cmp;

architecture rtl of eth_cmp is

    constant c_cfg_w     : natural := 1 + 1 + 32 + 32 + 11;
    constant c_sts_w     : natural := 3 + 4 * 32;
    -- TX frame limit and RX staging ring (records of one frame plus margin) from g_mtu
    constant c_max_frame : natural := f_min(g_mtu, c_eth_max_payload);
    constant c_ring_log2 : natural := f_log2c((g_mtu + 3) / 4 + 256);
    constant c_ring_l2   : natural := 10 + (c_ring_log2 - f_min(c_ring_log2, 10));  -- at least 10 (1024 DWORDs)

    signal s_cdc_eth_rst_meta : std_logic := '1';
    signal s_eth_rst          : std_logic := '1';

    -- configuration in the Ethernet domain
    signal s_cfg_app    : std_logic_vector(c_cfg_w - 1 downto 0);
    signal s_cfg_eth    : std_logic_vector(c_cfg_w - 1 downto 0);
    signal s_wait       : std_logic;
    signal s_acc_en     : std_logic;
    signal s_dsr_to     : unsigned(31 downto 0);
    signal s_acc_to     : unsigned(31 downto 0);
    signal s_max_fb     : unsigned(10 downto 0);
    signal s_link       : std_logic;
    signal s_clear      : std_logic;

    -- eth_mac Rx -> parser -> RX FIFO
    signal s_dsr        : std_logic;
    signal s_rf_data    : std_logic_vector(31 downto 0);
    signal s_rf_wr      : std_logic;
    signal s_rf_commit  : std_logic;
    signal s_rf_free    : t_fifo_level;
    signal s_frame_ok   : std_logic;
    signal s_frame_err  : std_logic;
    signal s_msg_drop   : std_logic;
    signal s_rf_drop    : std_logic;

    -- TX FIFO -> builder -> adapter -> eth_mac Tx
    signal s_tf_q       : std_logic_vector(31 downto 0);
    signal s_tf_empty   : std_logic;
    signal s_tf_rd      : std_logic;
    signal s_tf_used    : t_fifo_level;
    signal s_tf_clr     : std_logic;
    signal s_req        : std_logic;
    signal s_len        : std_logic_vector(10 downto 0);
    signal s_addr       : std_logic_vector(10 downto 0);
    signal s_q          : t_byte;
    signal s_busy       : std_logic;
    signal s_tx_done    : std_logic;
    signal s_rec_drop   : std_logic;
    signal s_rec_ovs    : std_logic;
    signal s_allowed    : std_logic;

    -- Data Sink Ready watchdog
    signal s_ready      : std_logic := '0';
    signal s_wd         : unsigned(31 downto 0) := (others => '0');
    signal s_div        : natural range 0 to c_eth_cycles_per_us - 1 := 0;

    -- status (Ethernet domain)
    signal s_tx_ovs     : std_logic := '0';
    signal s_rx_ovf     : std_logic := '0';
    signal s_tx_drop_n  : unsigned(31 downto 0) := (others => '0');
    signal s_tx_ovs_n   : unsigned(31 downto 0) := (others => '0');
    signal s_rx_drop_n  : unsigned(31 downto 0) := (others => '0');
    signal s_rx_err_n   : unsigned(31 downto 0) := (others => '0');
    signal s_sts_eth    : std_logic_vector(c_sts_w - 1 downto 0);
    signal s_sts_app    : std_logic_vector(c_sts_w - 1 downto 0);

    function f_sat_inc(v : unsigned(31 downto 0)) return unsigned is
    begin
        if v = x"FFFFFFFF" then
            return v;
        end if;
        return v + 1;
    end function f_sat_inc;

begin

    chk_mtu : assert g_mtu >= 64
        report "eth_cmp: g_mtu must be >= 64" severity failure;

    -- Ethernet clock: synchronize reset; s_eth_rst is the asynchronous reset of the Ethernet side
    proc_eth_rst : process(all)
    begin
        if rising_edge(i_eth_clk) then
            s_cdc_eth_rst_meta <= i_eth_rst;
            s_eth_rst          <= s_cdc_eth_rst_meta;
        end if;
    end process proc_eth_rst;

    ---------------------------------------------------------------------------
    -- configuration and control: application -> Ethernet domain
    ---------------------------------------------------------------------------
    asg_cfg_app : s_cfg_app <= i_wait_for_data_sink_ready & i_accumulation_enable & i_data_sink_ready_timeout_us &
                               i_accumulation_timeout_us & i_max_frame_bytes;

    cfg_sync_inst : entity work.eth_cmp_sync_bus
        generic map (
            g_width => c_cfg_w)
        port map (
            i_src_clk => i_clk,
            i_d       => s_cfg_app,
            i_dst_clk => i_eth_clk,
            o_q       => s_cfg_eth,
            o_upd     => open);

    asg_wait   : s_wait   <= s_cfg_eth(76);
    asg_acc_en : s_acc_en <= s_cfg_eth(75);
    asg_dsr_to : s_dsr_to <= unsigned(s_cfg_eth(74 downto 43));
    asg_acc_to : s_acc_to <= unsigned(s_cfg_eth(42 downto 11));
    asg_max_fb : s_max_fb <= unsigned(s_cfg_eth(10 downto 0));

    link_sync_inst : entity work.eth_cmp_sync_bit
        port map (
            i_clk => i_eth_clk,
            i_d   => i_link_up,
            o_q   => s_link);

    clear_sync_inst : entity work.eth_cmp_sync_pulse
        port map (
            i_src_clk => i_clk,
            i_pulse   => i_clear_status,
            i_dst_clk => i_eth_clk,
            o_pulse   => s_clear);

    ---------------------------------------------------------------------------
    -- RX path
    ---------------------------------------------------------------------------
    parser_inst : entity work.eth_cmp_rx_parser
        generic map (
            g_vendor_id  => g_vendor_id,
            g_fifo_depth => c_eth_cmp_fifo_dwords,
            g_ring_log2  => c_ring_l2)
        port map (
            i_clk         => i_eth_clk,
            i_rst         => s_eth_rst,
            i_data        => i_mac_rx_data,
            i_valid       => i_mac_rx_valid,
            i_last        => i_mac_rx_last,
            i_error       => i_mac_rx_error,
            i_meta        => i_mac_rx_meta,
            o_dsr         => s_dsr,
            o_fifo_data   => s_rf_data,
            o_fifo_wr     => s_rf_wr,
            o_fifo_commit => s_rf_commit,
            i_fifo_free   => s_rf_free,
            o_frame_ok    => s_frame_ok,
            o_frame_err   => s_frame_err,
            o_msg_dropped => s_msg_drop);

    rx_fifo_inst : entity work.eth_cmp_rx_fifo
        generic map (
            g_depth => c_eth_cmp_fifo_dwords)
        port map (
            i_wr_clk           => i_eth_clk,
            i_wr_data          => s_rf_data,
            i_wr               => s_rf_wr,
            i_commit           => s_rf_commit,
            o_wr_free_dwords   => s_rf_free,
            o_wr_drop          => s_rf_drop,
            i_rd_clk           => i_clk,
            i_rd_rst           => i_rst,
            o_data             => o_rx.data,
            o_valid            => o_rx.valid,
            i_ready            => i_rx.ready,
            o_available_dwords => o_rx.available_dwords);

    ---------------------------------------------------------------------------
    -- Data Sink Ready watchdog
    ---------------------------------------------------------------------------
    proc_dsr : process(all)
    begin
        if s_eth_rst = '1' then
            s_ready <= '0';
            s_wd    <= (others => '0');
            s_div   <= 0;
        elsif rising_edge(i_eth_clk) then
            if g_use_link and s_link = '0' then
                s_ready <= '0';
                s_wd    <= (others => '0');
                s_div   <= 0;
            elsif s_dsr = '1' then
                s_ready <= '1';
                s_wd    <= s_dsr_to;
                s_div   <= 0;
            elsif s_ready = '1' then
                if s_div = c_eth_cycles_per_us - 1 then
                    s_div <= 0;
                    if s_wd <= 1 then
                        s_ready <= '0';
                        s_wd    <= (others => '0');
                    else
                        s_wd <= s_wd - 1;
                    end if;
                else
                    s_div <= s_div + 1;
                end if;
            end if;
        end if;
    end process proc_dsr;

    asg_allowed : s_allowed <= (not s_wait) or s_ready;

    ---------------------------------------------------------------------------
    -- TX path
    ---------------------------------------------------------------------------
    tx_fifo_inst : entity work.eth_cmp_tx_fifo
        generic map (
            g_depth => c_eth_cmp_fifo_dwords)
        port map (
            i_wr_clk      => i_clk,
            i_wr_rst      => i_rst,
            i_data        => i_tx.data,
            i_valid       => i_tx.valid,
            o_ready       => o_tx.ready,
            o_free_dwords => o_tx.free_dwords,
            i_rd_clk      => i_eth_clk,
            o_q           => s_tf_q,
            o_empty       => s_tf_empty,
            i_rd          => s_tf_rd,
            o_used_dwords => s_tf_used,
            o_rd_clr      => s_tf_clr);

    builder_inst : entity work.eth_cmp_tx_builder
        generic map (
            g_device_id  => g_device_id,
            g_stream_id  => g_stream_id,
            g_vendor_id  => g_vendor_id,
            g_fifo_depth => c_eth_cmp_fifo_dwords,
            g_max_frame  => c_max_frame)
        port map (
            i_clk             => i_eth_clk,
            i_rst             => s_eth_rst,
            i_fifo_q          => s_tf_q,
            i_fifo_empty      => s_tf_empty,
            o_fifo_rd         => s_tf_rd,
            i_fifo_used       => s_tf_used,
            i_fifo_clr        => s_tf_clr,
            i_allowed         => s_allowed,
            i_acc_enable      => s_acc_en,
            i_acc_timeout_us  => s_acc_to,
            i_max_frame_bytes => s_max_fb,
            o_req             => s_req,
            o_len             => s_len,
            i_addr            => s_addr,
            o_q               => s_q,
            i_busy            => s_busy,
            o_frame_sent      => open,
            o_rec_dropped     => s_rec_drop,
            o_rec_oversize    => s_rec_ovs);

    adapter_inst : entity work.eth_cmp_tx_adapter
        generic map (
            g_dst_mac => g_dst_mac)
        port map (
            i_clk        => i_eth_clk,
            i_rst        => s_eth_rst,
            i_req        => s_req,
            i_len        => s_len,
            o_addr       => s_addr,
            i_q          => s_q,
            o_busy       => s_busy,
            o_done       => s_tx_done,
            o_req_valid  => o_mac_tx_req_valid,
            i_req_ready  => i_mac_tx_req_ready,
            o_req_meta   => o_mac_tx_req_meta,
            o_req_len    => o_mac_tx_req_len,
            o_data       => o_mac_tx_data,
            o_valid      => o_mac_tx_valid,
            o_last       => o_mac_tx_last,
            i_ready      => i_mac_tx_ready,
            i_req_reject => i_mac_tx_req_reject,
            i_underrun   => i_mac_tx_underrun);

    ---------------------------------------------------------------------------
    -- status: Ethernet -> application domain
    ---------------------------------------------------------------------------
    proc_status : process(all)
    begin
        if s_eth_rst = '1' then
            s_tx_ovs    <= '0';
            s_rx_ovf    <= '0';
            s_tx_drop_n <= (others => '0');
            s_tx_ovs_n  <= (others => '0');
            s_rx_drop_n <= (others => '0');
            s_rx_err_n  <= (others => '0');
        elsif rising_edge(i_eth_clk) then
            if s_clear = '1' then
                s_tx_ovs    <= '0';
                s_rx_ovf    <= '0';
                s_tx_drop_n <= (others => '0');
                s_tx_ovs_n  <= (others => '0');
                s_rx_drop_n <= (others => '0');
                s_rx_err_n  <= (others => '0');
            else
                if s_rec_drop = '1' then
                    s_tx_drop_n <= f_sat_inc(s_tx_drop_n);
                end if;
                if s_rec_ovs = '1' then
                    s_tx_ovs   <= '1';
                    s_tx_ovs_n <= f_sat_inc(s_tx_ovs_n);
                end if;
                if s_msg_drop = '1' or s_rf_drop = '1' then
                    s_rx_ovf    <= '1';
                    s_rx_drop_n <= f_sat_inc(s_rx_drop_n);
                end if;
                if s_frame_err = '1' then
                    s_rx_err_n <= f_sat_inc(s_rx_err_n);
                end if;
            end if;
        end if;
    end process proc_status;

    asg_sts_eth : s_sts_eth <= s_ready & s_tx_ovs & s_rx_ovf & std_logic_vector(s_tx_drop_n) & std_logic_vector(s_tx_ovs_n) &
                               std_logic_vector(s_rx_drop_n) & std_logic_vector(s_rx_err_n);

    sts_sync_inst : entity work.eth_cmp_sync_bus
        generic map (
            g_width => c_sts_w)
        port map (
            i_src_clk => i_eth_clk,
            i_d       => s_sts_eth,
            i_dst_clk => i_clk,
            o_q       => s_sts_app,
            o_upd     => open);

    asg_data_sink_ready    : o_data_sink_ready    <= s_sts_app(130);
    asg_tx_oversize        : o_tx_oversize        <= s_sts_app(129);
    asg_rx_overflow        : o_rx_overflow        <= s_sts_app(128);
    asg_tx_dropped_count   : o_tx_dropped_count   <= s_sts_app(127 downto 96);
    asg_tx_oversize_count  : o_tx_oversize_count  <= s_sts_app(95 downto 64);
    asg_rx_dropped_count   : o_rx_dropped_count   <= s_sts_app(63 downto 32);
    asg_rx_frame_err_count : o_rx_frame_err_count <= s_sts_app(31 downto 0);

    ev_tx_inst : entity work.eth_cmp_sync_pulse
        port map (
            i_src_clk => i_eth_clk,
            i_pulse   => s_tx_done,
            i_dst_clk => i_clk,
            o_pulse   => o_tx_frame);
    ev_rx_inst : entity work.eth_cmp_sync_pulse
        port map (
            i_src_clk => i_eth_clk,
            i_pulse   => s_frame_ok,
            i_dst_clk => i_clk,
            o_pulse   => o_rx_frame);
    ev_err_inst : entity work.eth_cmp_sync_pulse
        port map (
            i_src_clk => i_eth_clk,
            i_pulse   => s_frame_err,
            i_dst_clk => i_clk,
            o_pulse   => o_rx_err);

end architecture rtl;
