// ============================================================================
//  bram_controller
//    PC --UART--> [blocks of 80 words] --> BRAM --> PSA --> PIPO --> GCA
//    PC <--UART-- [GCA's captured block, 80 words, big-endian] <-- GCA
//
//  Frame (PC -> FPGA):  0x53 | 0x52 (FPGA ack) | count_hi count_lo | 4*count bytes
//  Frame (FPGA -> PC):  for every 80-word block: 320 bytes read back from the GCA
//                       after all blocks: 0x12
//
//  Fixes against the previous version:
//   1. The BRAM write used to fire on the FIRST BYTE OF THE NEXT WORD, with
//      addra incremented in the same clock, so every block landed one address
//      too high and the LAST block of a transfer was never written at all
//      (that is why a 560-word run ended at word 480, and why an exactly-80-word
//      run never wrote anything and showed stale BRAM data).
//      Now a block is written the moment its last word is complete.
//   2. The BRAM read used to be re-issued every clock while the PSA's
//      data_request was high, so several blocks were read per PSA fetch and
//      the PSA sampled the BRAM output before it was valid. Now it is a proper
//      request/offer/acknowledge handshake: one block per PSA request.
//   3. 0x12 is sent only after the last block has really reached the GCA and has
//      been read back to the PC.
// ============================================================================
module bram_controller #(
    parameter CLKS_PER_BIT = 108,   // 100 MHz / 921600 baud ~= 108
    parameter MAX_WORDS    = 80,    // words per block (= PSA patch size)
    parameter READ_WAIT    = 4      // clocks to wait after enb before data is trusted (>= BRAM latency + 1)
)(
    input clk,
    input rst,
    input rx,
    input data_request,             // PSA  -> controller : "I am ready for the next block"
    output rx_dv,
    output [2559:0] data_out,       // block read from the BRAM
    output reg [15:0] word_count,
    output reg send_request,        // controller -> PSA  : "data_out is valid, take it"
    input gca_batch_valid,          // GCA  -> controller : pulse, a block was captured
    input [2559:0] gca_result,      // GCA's captured block (stable until the next capture)
    output tx
);

    // UART
    wire [7:0] rx_byte;
    wire tx_busy;
    reg tx_start;
    reg [7:0] tx_byte;

    // BRAM
    reg [2559:0] write_buffer;
    wire [2559:0] bram_data_out;
    reg wr_en;
    reg ena;
    reg enb;
    reg [10:0] addra;
    reg [10:0] addrb;

    // Reception bookkeeping
    reg [1:0]  byte_count;
    reg [6:0]  word_index;          // word position inside the current block (0..MAX_WORDS-1)
    reg [15:0] word_count_reg;      // total words announced by the PC
    reg [15:0] received_words;
    reg [15:0] current_word;
    reg [31:0] packet_former_out;
    reg [10:0] block_cnt;           // blocks written to the BRAM
    reg [10:0] blocks_left;         // blocks still to hand to the PSA
    reg [3:0]  wait_cnt;
    reg        gca_flag;            // sticky copy of gca_batch_valid
    reg [6:0]  tx_word;
    reg [1:0]  tx_sub;
    reg [4:0]  state;

    assign data_out = bram_data_out;

    blk_mem_gen_0 your_instance_name (
        .clka(clk),   .ena(ena),   .wea(wr_en),
        .addra(addra), .dina(write_buffer),
        .clkb(clk),   .enb(enb),   .addrb(addrb),
        .doutb(bram_data_out)
    );

    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) uart_inst (
        .clk(clk), .rx_serial(rx), .rx_dv(rx_dv), .rx_byte(rx_byte)
    );

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) uart_tx_inst (
        .clk(clk), .tx_start(tx_start), .tx_end(1'b0),
        .tx_byte(tx_byte), .tx_serial(tx), .tx_busy(tx_busy)
    );

    localparam IDLE         = 5'd0;
    localparam RESP_ACK     = 5'd1;
    localparam GET_LENGTH   = 5'd2;
    localparam RECEIVE_DATA = 5'd3;
    localparam WRITE_BLOCK  = 5'd4;
    localparam WRITE_DONE   = 5'd5;
    localparam STREAM_REQ   = 5'd6;
    localparam STREAM_WAIT  = 5'd7;
    localparam STREAM_OFFER = 5'd8;
    localparam WAIT_GCA     = 5'd9;
    localparam TX_LOAD      = 5'd10;
    localparam TX_GAP       = 5'd11;
    localparam TX_WAIT      = 5'd12;
    localparam DONE_ACK     = 5'd13;

    localparam [7:0] ACK_BATCH_DONE = 8'h12;

    always @(posedge clk) begin
        tx_start <= 1'b0;
        wr_en    <= 1'b0;
        ena      <= 1'b0;
        enb      <= 1'b0;

        if (rst) begin
            state          <= IDLE;
            byte_count     <= 2'd0;
            word_count_reg <= 16'd0;
            received_words <= 16'd0;
            current_word   <= 16'd0;
            word_index     <= 7'd0;
            block_cnt      <= 11'd0;
            blocks_left    <= 11'd0;
            wait_cnt       <= 4'd0;
            gca_flag       <= 1'b0;
            tx_word        <= 7'd0;
            tx_sub         <= 2'd0;
            addra          <= 11'd0;
            addrb          <= 11'd0;
            packet_former_out <= 32'd0;
            write_buffer   <= 2560'd0;
            tx_byte        <= 8'd0;
            word_count     <= 16'd0;
            send_request   <= 1'b0;
        end else begin
            case (state)

                IDLE: begin
                    send_request <= 1'b0;
                    if (rx_dv && rx_byte == 8'h53) begin      // PC sent 'S'
                        byte_count     <= 2'd0;
                        received_words <= 16'd0;
                        word_index     <= 7'd0;
                        block_cnt      <= 11'd0;
                        addra          <= 11'd0;
                        addrb          <= 11'd0;
                        gca_flag       <= 1'b0;
                        write_buffer   <= 2560'd0;
                        state          <= RESP_ACK;
                    end
                end

                RESP_ACK: begin
                    if (!tx_busy) begin
                        tx_byte  <= 8'h52;                    // FPGA -> PC 'R'
                        tx_start <= 1'b1;
                        state    <= GET_LENGTH;
                    end
                end

                GET_LENGTH: begin
                    if (rx_dv) begin
                        current_word <= {current_word[7:0], rx_byte};
                        if (byte_count == 2'd1) begin
                            word_count_reg <= {current_word[7:0], rx_byte};
                            byte_count     <= 2'd0;
                            received_words <= 16'd0;
                            word_index     <= 7'd0;
                            if ({current_word[7:0], rx_byte} == 16'd0) state <= DONE_ACK;
                            else                                       state <= RECEIVE_DATA;
                        end else begin
                            byte_count <= byte_count + 1'b1;
                        end
                    end
                end

                // ---- receive words, one BRAM entry (MAX_WORDS words) at a time ----
                RECEIVE_DATA: begin
                    if (rx_dv) begin
                        packet_former_out <= {packet_former_out[23:0], rx_byte};
                        if (byte_count == 2'd3) begin
                            byte_count     <= 2'd0;
                            received_words <= received_words + 1'b1;
                            write_buffer[word_index*32 +: 32] <= {packet_former_out[23:0], rx_byte};
                            word_index     <= word_index + 1'b1;
                            // block full, or last word of the transfer: write it now
                            if (word_index == MAX_WORDS-1 || received_words + 1'b1 == word_count_reg)
                                state <= WRITE_BLOCK;
                        end else begin
                            byte_count <= byte_count + 1'b1;
                        end
                    end
                end

                WRITE_BLOCK: begin                // write_buffer is complete and stable here
                    ena   <= 1'b1;
                    wr_en <= 1'b1;
                    state <= WRITE_DONE;
                end

                WRITE_DONE: begin                 // BRAM performs the write on this clock edge
                    addra        <= addra + 1'b1;
                    block_cnt    <= block_cnt + 1'b1;
                    word_index   <= 7'd0;
                    write_buffer <= 2560'd0;      // so a short last block is zero padded
                    if (received_words == word_count_reg) begin
                        blocks_left <= block_cnt + 1'b1;
                        addrb       <= 11'd0;
                        state       <= STREAM_REQ;
                    end else begin
                        state <= RECEIVE_DATA;
                    end
                end

                // ---- hand the blocks to the PSA one at a time ----
                STREAM_REQ: begin
                    send_request <= 1'b0;
                    if (blocks_left == 11'd0) begin
                        state <= DONE_ACK;
                    end else if (data_request) begin   // PSA wants a block
                        enb      <= 1'b1;               // BRAM read of addrb
                        wait_cnt <= 4'd0;
                        state    <= STREAM_WAIT;
                    end
                end

                STREAM_WAIT: begin                    // let the BRAM output become valid
                    if (wait_cnt == READ_WAIT-1) state <= STREAM_OFFER;
                    else                          wait_cnt <= wait_cnt + 1'b1;
                end

                STREAM_OFFER: begin
                    send_request <= 1'b1;              // data_out is valid
                    word_count   <= MAX_WORDS;
                    if (!data_request) begin           // PSA took it and dropped its request
                        send_request <= 1'b0;
                        addrb        <= addrb + 1'b1;
                        blocks_left  <= blocks_left - 1'b1;
                        state        <= WAIT_GCA;
                    end
                end

                // ---- wait until the GCA has captured this block, then send it back ----
                WAIT_GCA: begin
                    if (gca_flag) begin
                        gca_flag <= 1'b0;
                        tx_word  <= 7'd0;
                        tx_sub   <= 2'd0;
                        state    <= TX_LOAD;
                    end
                end

                TX_LOAD: begin
                    if (!tx_busy) begin
                        tx_byte  <= gca_result[tx_word*32 + 24 - tx_sub*8 +: 8];   // big-endian
                        tx_start <= 1'b1;
                        state    <= TX_GAP;
                    end
                end

                TX_GAP: state <= TX_WAIT;             // give uart_tx one clock to raise tx_busy

                TX_WAIT: begin
                    if (!tx_busy) begin
                        if (tx_sub == 2'd3) begin
                            tx_sub <= 2'd0;
                            if (tx_word == MAX_WORDS-1) state <= STREAM_REQ;   // block fully sent
                            else begin
                                tx_word <= tx_word + 1'b1;
                                state   <= TX_LOAD;
                            end
                        end else begin
                            tx_sub <= tx_sub + 1'b1;
                            state  <= TX_LOAD;
                        end
                    end
                end

                DONE_ACK: begin
                    if (!tx_busy) begin
                        tx_byte  <= ACK_BATCH_DONE;   // 0x12: everything processed and returned
                        tx_start <= 1'b1;
                        state    <= IDLE;
                    end
                end

                default: state <= IDLE;
            endcase

            if (gca_batch_valid) gca_flag <= 1'b1;
        end
    end

endmodule