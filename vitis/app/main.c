/*
 * Bare-metal Zynq PS loader for the AXI-DMA DDR replay path.
 * Receives preprocessed packed events over UART into PS DDR, then starts DMA.
 * After each replay it reads the PL LatencyRecorder (latency_rec_0) and sends
 * its stats plus every event's latency back over UART (see dump_latencies).
 */
#include "xaxidma.h"
#include "xil_cache.h"
#include "xil_io.h"
#include "sleep.h"
#include "xil_printf.h"
#include "xuartps_hw.h"
#include "bspconfig.h"
#include "xparameters.h"
#include "xstatus.h"
#include <stdint.h>

#define MAX_EVENTS 65536U
#define EVENT_BYTES 16U
#define MAX_EVENT_BYTES (MAX_EVENTS * EVENT_BYTES)
#define UART_CHUNK_BYTES 1024U
#define DMA_MAX_TRANSFER_BYTES ((1U << XPAR_AXI_DMA_0_SG_LENGTH_WIDTH) - 1U)
#define DMA_CHUNK_BYTES ((DMA_MAX_TRANSFER_BYTES / EVENT_BYTES) * EVENT_BYTES)

#if defined(__GNUC__)
static uint32_t event_words[MAX_EVENTS * 4U] __attribute__((aligned(64)));
#else
static uint32_t event_words[MAX_EVENTS * 4U];
#endif

static XAxiDma Dma;

/* LatencyRecorder (latency_rec_0). Must match the address assigned by
 * scripts/add_latency_recorder.tcl in the Vivado project. */
#define LATREC_BASE         0x43C00000U
#define LATREC_ID           0x00U
#define LATREC_COUNT        0x04U
#define LATREC_SUM_LO       0x08U
#define LATREC_SUM_HI       0x0CU
#define LATREC_MAX          0x10U
#define LATREC_MIN          0x14U
#define LATREC_FIRST        0x18U
#define LATREC_LAST         0x1CU
#define LATREC_OVERFLOW     0x20U
#define LATREC_DEPTH        0x24U
#define LATREC_LOG          0x40000U
#define LATREC_ID_VALUE     0x4C415431U   /* "LAT1" */

/* Zynq SLCR: FPGA_RST_CTRL bit 0 drives FCLK_RESET0_N (1 = reset asserted). */
#define SLCR_LOCK_ADDR      0xF8000004U
#define SLCR_UNLOCK_ADDR    0xF8000008U
#define SLCR_FPGA_RST_CTRL  0xF8000240U
#define SLCR_LOCK_KEY       0x767BU
#define SLCR_UNLOCK_KEY     0xDF0DU

/* Host sends a little-endian byte count followed by packed, little-endian
 * event records. ACK every block to pace the UART transfer. */
static int receive_events_to_ddr(uint32_t *event_count)
{
    uint32_t length = 0U;
    uint32_t received;
    uint32_t i;

    xil_printf("UART packed-event receiver ready. Send message_preprocessed.bin.\r\n");
    /* Repeat READY once a second until the host starts sending, so the host
     * script can be started before or after this loader. */
    while (!XUartPs_IsReceiveData(STDIN_BASEADDRESS)) {
        uint32_t t;
        xil_printf("READY\r\n");
        for (t = 0U; t < 1000U && !XUartPs_IsReceiveData(STDIN_BASEADDRESS); ++t)
            usleep(1000);
    }
    for (i = 0U; i < 4U; ++i)
        length |= ((uint32_t)(uint8_t)inbyte()) << (8U * i);

    if (length == 0U || length > MAX_EVENT_BYTES || (length % EVENT_BYTES) != 0U) {
        xil_printf("Invalid event transfer length: %u\r\n", (unsigned int)length);
        return XST_FAILURE;
    }

    for (received = 0U; received < length; ++received) {
        uint32_t word_index = received / 4U;
        uint32_t byte_shift = (received % 4U) * 8U;
        if (byte_shift == 0U)
            event_words[word_index] = 0U;
        event_words[word_index] |= ((uint32_t)(uint8_t)inbyte()) << byte_shift;

        if (((received + 1U) % UART_CHUNK_BYTES) == 0U || received + 1U == length)
            outbyte('K');
    }

    *event_count = length / EVENT_BYTES;
    xil_printf("Packed events received: %u\r\n", (unsigned int)*event_count);
    return XST_SUCCESS;
}

/* Pulse the PL reset. proc_sys_reset then resets the DMA, adapter, parser and
 * order book (which clears its BRAMs and restarts dbg_event_index at 0). The
 * ILA has no reset, so an armed capture survives this. */
static void reset_pl(void)
{
    Xil_Out32(SLCR_UNLOCK_ADDR, SLCR_UNLOCK_KEY);
    Xil_Out32(SLCR_FPGA_RST_CTRL, Xil_In32(SLCR_FPGA_RST_CTRL) | 0x1U);
    usleep(100);
    Xil_Out32(SLCR_FPGA_RST_CTRL, Xil_In32(SLCR_FPGA_RST_CTRL) & ~0x1U);
    Xil_Out32(SLCR_LOCK_ADDR, SLCR_LOCK_KEY);
    usleep(1000);
}

static int init_dma(void)
{
    XAxiDma_Config *cfg;
    int status;

#ifdef SDT
    cfg = XAxiDma_LookupConfig(XPAR_XAXIDMA_0_BASEADDR);
#else
    cfg = XAxiDma_LookupConfig(XPAR_AXIDMA_0_DEVICE_ID);
#endif
    if (cfg == NULL) {
        xil_printf("AXI DMA config not found\r\n");
        return XST_FAILURE;
    }
    status = XAxiDma_CfgInitialize(&Dma, cfg);
    if (status != XST_SUCCESS || XAxiDma_HasSg(&Dma)) {
        xil_printf("AXI DMA init failed or SG mode is enabled\r\n");
        return XST_FAILURE;
    }
    return XST_SUCCESS;
}

static int replay_events(uint32_t event_count)
{
    uint32_t transfer_bytes = event_count * EVENT_BYTES;
    uint32_t offset;
    int status;

    xil_printf("Streaming %u events (%u bytes) from DDR in chunks up to %u bytes\r\n",
               (unsigned int)event_count, (unsigned int)transfer_bytes,
               (unsigned int)DMA_CHUNK_BYTES);
    for (offset = 0U; offset < transfer_bytes; ) {
        uint32_t chunk_bytes = transfer_bytes - offset;
        if (chunk_bytes > DMA_CHUNK_BYTES)
            chunk_bytes = DMA_CHUNK_BYTES;

        status = XAxiDma_SimpleTransfer(&Dma,
                                        (UINTPTR)&event_words[offset / sizeof(uint32_t)],
                                        chunk_bytes, XAXIDMA_DMA_TO_DEVICE);
        if (status != XST_SUCCESS) {
            xil_printf("MM2S transfer start failed at byte %u: %d\r\n",
                       (unsigned int)offset, status);
            return XST_FAILURE;
        }

        while (XAxiDma_Busy(&Dma, XAXIDMA_DMA_TO_DEVICE)) {
            /* Backpressure follows the parser and book ready/valid signals. */
        }
        offset += chunk_bytes;
    }

    xil_printf("DDR replay DMA complete (%u bytes); FPGA may still be processing the last event\r\n",
               (unsigned int)transfer_bytes);
    return XST_SUCCESS;
}

/* Wait for the book to finish the last event, then send the recorder's stats and
 * the per-event log. Protocol (the host scripts parse this):
 *   LATSTATS count=.. sum_hi=.. sum_lo=.. max=.. min=.. first=.. last=.. overflow=..\r\n
 *   LATDUMP <n>\r\n  followed by n little-endian uint16 latencies (cycles), then
 *   \r\nLATDUMP_END\r\n */
static void dump_latencies(uint32_t expected)
{
    uint32_t id = Xil_In32(LATREC_BASE + LATREC_ID);
    uint32_t count, prev = 0xFFFFFFFFU, idle_polls = 0U, depth, n, i;

    if (id != LATREC_ID_VALUE) {
        xil_printf("LATREC not found at 0x%08x (read 0x%08x): program the bitstream built with latency_rec_0\r\n",
                   (unsigned int)LATREC_BASE, (unsigned int)id);
        return;
    }
    /* The DMA finishes before the book has processed the last events. Stop
     * waiting when every event is recorded or the count stops moving for ~10 ms. */
    for (;;) {
        count = Xil_In32(LATREC_BASE + LATREC_COUNT);
        if (count >= expected)
            break;
        if (count == prev) {
            if (++idle_polls > 1000U)
                break;
        } else {
            idle_polls = 0U;
        }
        prev = count;
        usleep(10);
    }

    xil_printf("LATSTATS count=%u sum_hi=%u sum_lo=%u max=%u min=%u first=%u last=%u overflow=%u\r\n",
               (unsigned int)count,
               (unsigned int)Xil_In32(LATREC_BASE + LATREC_SUM_HI),
               (unsigned int)Xil_In32(LATREC_BASE + LATREC_SUM_LO),
               (unsigned int)Xil_In32(LATREC_BASE + LATREC_MAX),
               (unsigned int)Xil_In32(LATREC_BASE + LATREC_MIN),
               (unsigned int)Xil_In32(LATREC_BASE + LATREC_FIRST),
               (unsigned int)Xil_In32(LATREC_BASE + LATREC_LAST),
               (unsigned int)Xil_In32(LATREC_BASE + LATREC_OVERFLOW));
    if (count != expected)
        xil_printf("LATREC warning: %u events recorded, %u sent\r\n",
                   (unsigned int)count, (unsigned int)expected);

    depth = Xil_In32(LATREC_BASE + LATREC_DEPTH);
    n = (count < depth) ? count : depth;
    xil_printf("LATDUMP %u\r\n", (unsigned int)n);
    for (i = 0U; i < n; ++i) {
        uint32_t v = Xil_In32(LATREC_BASE + LATREC_LOG + 4U * i);
        outbyte((char)(v & 0xFFU));
        outbyte((char)((v >> 8) & 0xFFU));
    }
    xil_printf("\r\nLATDUMP_END\r\n");
}

int main(void)
{
    uint32_t event_count = 0U;

    if (receive_events_to_ddr(&event_count) != XST_SUCCESS)
        return XST_FAILURE;

    Xil_DCacheFlushRange((UINTPTR)event_words, event_count * EVENT_BYTES);

    if (init_dma() != XST_SUCCESS || replay_events(event_count) != XST_SUCCESS)
        return XST_FAILURE;
    dump_latencies(event_count);

    /* Debug loop for the ILA: replay the same events from DDR on demand. */
    for (;;) {
        char c;
        xil_printf("REPLAY_READY: send 'r' to reset the PL and replay %u events from DDR\r\n",
                   (unsigned int)event_count);
        c = (char)inbyte();
        if (c != 'r' && c != 'R')
            continue;
        reset_pl();
        if (init_dma() != XST_SUCCESS || replay_events(event_count) != XST_SUCCESS)
            return XST_FAILURE;
        dump_latencies(event_count);
    }
}
