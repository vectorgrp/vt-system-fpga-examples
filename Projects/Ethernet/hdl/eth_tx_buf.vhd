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

-- eth_tx_buf.vhd
-- Protocol-neutral transmit buffer with clock domain crossing from the user clock to the Ethernet clock.
-- Fits any layer with the Tx contract of the README.md (Interfaces between the layers) (send job with length,
-- after which the lower layer pulls the bytes), e.g. eth_udp, eth_mac or later CMP.
--
--   * User side (i_clk, i_rst):
--     - Each change of i_wr writes i_data to the end of the buffer (g_size bytes). When the
--       buffer is full and while sending, written bytes are discarded.
--     - Each change of i_send (or a pulse on i_send_pls, e.g. from the send cycle) sends the
--       whole buffer content; nothing happens if the buffer is empty. With the send command i_param
--       is taken over (e.g. the UDP target port); it is held stable at o_param on the Ethernet side from the
--       first job until the end of sending.
--     - o_level = fill level in bytes (stays unchanged while sending, 0 afterwards).
--       o_busy = '1' from the send command until the buffer is free again.
--   * Ethernet side (i_eth_clk, i_eth_rst):
--     - Job o_req_valid/i_req_ready with o_req_len (payload bytes of this frame, 16 bits).
--       If the content does not fit into one frame (g_max_frame bytes), it is split into several
--       jobs (g_max_frame bytes each, the last one with the remainder) until the buffer is empty.
--     - Data o_data/o_valid/o_last/i_ready: After the accepted job, o_valid = '1' until
--       the last byte (o_last), independent of i_ready; each byte counts as taken when
--       i_ready = '1'. The RAM is read synchronously: the read address already points to the
--       next byte when i_ready takes the current one (read-ahead), so a byte is available in every clock,
--       even with i_ready in every clock.
--     - Only after the last byte of the last frame is the buffer released (message to
--       the user clock, fill level 0); o_eth_done outputs a pulse for this.
--     - i_abort (pulse, e.g. o_tx_req_reject or o_tx_underrun of the lower layer): ends
--       a running transmission immediately (also between frames), the rest of the buffer is
--       discarded and the buffer is released (pulse on o_eth_abort instead of o_eth_done). Outside
--       a transmission, i_abort is ignored.
--   * Clock domain crossing by toggle handshake: length and parameter are held in s_cdc_*_hold registers,
--     which are only written again after the release; the first synchronizer stages
--     are called s_cdc_*_meta (SDC: false path to *_meta, from *_hold).
--   * Memory: simple dual-port RAM (write in the user clock, synchronous read in the
--     Ethernet clock) -> M10K.
--   * Reset: both sides have their own asynchronous reset (already synchronized), they
--     must be triggered together. A reset of the Ethernet side only during sending
--     does not release the buffer  (as before).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_tx_buf is
    generic (
        g_size        : positive := 1472;   -- buffer size in bytes
        g_max_frame   : positive := 1472;   -- at most this many bytes per job (UDP: g_mtu - 28)
        g_param_width : positive := 16      -- width of i_param/o_param
    );
    port (
        -- User side
        i_clk       : in  std_logic;
        i_rst       : in  std_logic;
        i_data      : in  t_byte;
        i_wr        : in  std_logic;                                    -- toggle: write i_data
        i_send      : in  std_logic;                                    -- toggle: send buffer
        i_send_pls  : in  std_logic                                     := '0';   -- pulse: send buffer
        i_param     : in  std_logic_vector(g_param_width - 1 downto 0) := (others => '0');
        o_level     : out natural range 0 to g_size;
        o_busy      : out std_logic;
        -- Ethernet side
        i_eth_clk   : in  std_logic;
        i_eth_rst   : in  std_logic;
        o_req_valid : out std_logic                                    := '0';
        i_req_ready : in  std_logic;
        o_req_len   : out std_logic_vector(15 downto 0)                := (others => '0');
        o_param     : out std_logic_vector(g_param_width - 1 downto 0) := (others => '0');
        o_data      : out t_byte;
        o_valid     : out std_logic;
        o_last      : out std_logic;
        i_ready     : in  std_logic;
        i_abort     : in  std_logic                                    := '0';
        o_eth_done  : out std_logic                                    := '0';   -- pulse: buffer sent
        o_eth_abort : out std_logic                                    := '0'    -- pulse: sending aborted
    );
end entity eth_tx_buf;

architecture rtl of eth_tx_buf is

    subtype t_idx is natural range 0 to g_size - 1;

    -- Memory
    type t_ram is array (0 to g_size - 1) of t_byte;
    signal s_ram                  : t_ram;
    signal s_raddr                : t_idx;
    signal s_ram_q                : t_byte                                       := (others => '0');

    -- User side
    signal s_wr_d                 : std_logic                                    := '0';
    signal s_send_d               : std_logic                                    := '0';
    signal s_wr_cnt               : natural range 0 to g_size                    := 0;
    signal s_busy                 : std_logic                                    := '0';
    signal s_push                 : std_logic;
    signal s_tx_tgl               : std_logic                                    := '0';
    signal s_cdc_txbuf_len_hold   : natural range 0 to g_size                    := 0;
    signal s_cdc_txbuf_param_hold : std_logic_vector(g_param_width - 1 downto 0) := (others => '0');
    signal s_cdc_txdone_tgl_meta  : std_logic                                    := '0';
    signal s_txdone_tgl_s         : std_logic_vector(1 downto 0)                 := (others => '0');

    -- Ethernet side
    type t_eth_state is (E_IDLE, E_REQ, E_DATA);
    signal s_state                : t_eth_state                                  := E_IDLE;
    signal s_cdc_tx_tgl_meta      : std_logic                                    := '0';
    signal s_tx_tgl_s             : std_logic_vector(1 downto 0)                 := (others => '0');
    signal s_txdone_tgl           : std_logic                                    := '0';
    signal s_rem                  : natural range 0 to g_size                    := 0;   -- bytes after this frame
    signal s_rd                   : t_idx                                        := 0;   -- buffer address of the current byte
    signal s_n                    : natural range 0 to g_max_frame - 1           := 0;   -- index in the frame
    signal s_n_last               : natural range 0 to g_max_frame - 1           := 0;   -- index of the last byte
    signal s_take                 : std_logic;                                           -- byte is taken

begin

    ---------------------------------------------------------------------------
    -- User side: fill buffer, send command
    ---------------------------------------------------------------------------
    asg_push : s_push <= '1' when i_wr /= s_wr_d and s_busy = '0' and s_wr_cnt < g_size else '0';

    asg_level : o_level <= s_wr_cnt;

    asg_busy : o_busy <= s_busy;

    proc_ram_wr : process(all)
    begin
        if rising_edge(i_clk) then
            if s_push = '1' then
                s_ram(s_wr_cnt) <= i_data;
            end if;
        end if;
    end process proc_ram_wr;

    proc_user : process(all)
        variable v_trig : boolean;
        variable v_cnt  : natural range 0 to g_size;
    begin
        if i_rst = '1' then
            s_wr_d                 <= '0';
            s_send_d               <= '0';
            s_wr_cnt               <= 0;
            s_busy                 <= '0';
            s_tx_tgl               <= '0';
            s_cdc_txbuf_len_hold   <= 0;
            s_cdc_txbuf_param_hold <= (others => '0');
            s_cdc_txdone_tgl_meta  <= '0';
            s_txdone_tgl_s         <= (others => '0');
        elsif rising_edge(i_clk) then
            s_wr_d                <= i_wr;
            s_send_d              <= i_send;
            s_cdc_txdone_tgl_meta <= s_txdone_tgl;
            s_txdone_tgl_s        <= s_txdone_tgl_s(0) & s_cdc_txdone_tgl_meta;
            v_trig := i_send /= s_send_d or i_send_pls = '1';
            -- fill level incl. a byte that is written in this clock
            v_cnt := s_wr_cnt;
            if s_push = '1' then
                v_cnt := s_wr_cnt + 1;
            end if;
            if s_txdone_tgl_s(1) /= s_txdone_tgl_s(0) then
                -- buffer is sent (or discarded): empty and free again
                s_wr_cnt <= 0;
                s_busy   <= '0';
            elsif s_busy = '0' then
                s_wr_cnt <= v_cnt;
                if v_trig and v_cnt > 0 then
                    s_cdc_txbuf_len_hold   <= v_cnt;
                    s_cdc_txbuf_param_hold <= i_param;
                    s_tx_tgl               <= not s_tx_tgl;
                    s_busy                 <= '1';
                end if;
            end if;
        end if;
    end process proc_user;

    ---------------------------------------------------------------------------
    -- Ethernet side: place jobs, deliver bytes
    ---------------------------------------------------------------------------
    asg_take : s_take <= '1' when s_state = E_DATA and i_ready = '1' else '0';

    asg_valid : o_valid <= '1' when s_state = E_DATA else '0';

    asg_last : o_last <= '1' when s_state = E_DATA and s_n = s_n_last else '0';

    asg_data : o_data <= s_ram_q;

    -- Read-ahead: if the current byte is taken, the address of the next one is already present,
    -- so that s_ram_q shows the next byte in the next clock
    asg_raddr : s_raddr <= f_min(s_rd + 1, g_size - 1) when s_take = '1' else s_rd;

    proc_ram_rd : process(all)
    begin
        if rising_edge(i_eth_clk) then
            s_ram_q <= s_ram(s_raddr);
        end if;
    end process proc_ram_rd;

    proc_eth : process(all)
        variable v_len : natural range 0 to g_max_frame;
        variable v_end : boolean;   -- transmission finished (release buffer)
    begin
        if i_eth_rst = '1' then
            s_state           <= E_IDLE;
            s_cdc_tx_tgl_meta <= '0';
            s_tx_tgl_s        <= (others => '0');
            s_txdone_tgl      <= '0';
            s_rem             <= 0;
            s_rd              <= 0;
            s_n               <= 0;
            s_n_last          <= 0;
            o_req_valid       <= '0';
            o_req_len         <= (others => '0');
            o_param           <= (others => '0');
            o_eth_done        <= '0';
            o_eth_abort       <= '0';
        elsif rising_edge(i_eth_clk) then
            s_cdc_tx_tgl_meta <= s_tx_tgl;
            s_tx_tgl_s        <= s_tx_tgl_s(0) & s_cdc_tx_tgl_meta;
            o_eth_done        <= '0';
            o_eth_abort       <= '0';
            v_end             := false;
            --
            case s_state is
                --
                when E_IDLE =>
                    if s_tx_tgl_s(1) /= s_tx_tgl_s(0) then
                        -- new transmission: first frame with at most g_max_frame bytes
                        o_param <= s_cdc_txbuf_param_hold;
                        s_rd    <= 0;
                        s_n     <= 0;
                        if s_cdc_txbuf_len_hold = 0 then
                            v_end := true;   -- does not occur (an empty buffer is not sent)
                        else
                            v_len       := f_min(s_cdc_txbuf_len_hold, g_max_frame);
                            s_rem       <= s_cdc_txbuf_len_hold - v_len;
                            s_n_last    <= v_len - 1;
                            o_req_len   <= std_logic_vector(to_unsigned(v_len, 16));
                            o_req_valid <= '1';
                            s_state     <= E_REQ;
                        end if;
                    end if;
                --
                when E_REQ =>
                    if i_req_ready = '1' then
                        o_req_valid <= '0';
                        s_state     <= E_DATA;
                    end if;
                --
                when E_DATA =>
                    if i_ready = '1' then
                        s_rd <= f_min(s_rd + 1, g_size - 1);
                        if s_n = s_n_last then
                            s_n <= 0;
                            if s_rem = 0 then
                                v_end := true;
                            else
                                -- next frame with the remainder
                                v_len       := f_min(s_rem, g_max_frame);
                                s_rem       <= s_rem - v_len;
                                s_n_last    <= v_len - 1;
                                o_req_len   <= std_logic_vector(to_unsigned(v_len, 16));
                                o_req_valid <= '1';
                                s_state     <= E_REQ;
                            end if;
                        else
                            s_n <= s_n + 1;
                        end if;
                    end if;
            --
            end case;
            --
            -- abort from below: end transmission, discard remainder
            if i_abort = '1' and s_state /= E_IDLE then
                v_end := true;
                o_eth_abort <= '1';
            elsif v_end then
                o_eth_done <= '1';
            end if;
            if v_end then
                o_req_valid  <= '0';
                s_rd         <= 0;
                s_n          <= 0;
                s_txdone_tgl <= not s_txdone_tgl;
                s_state      <= E_IDLE;
            end if;
        end if;
    end process proc_eth;

end architecture rtl;
