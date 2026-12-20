module gca#(
    parameter integer data_width = 32,
    parameter integer slots = 80,
    parameter integer word_count_width = $clog2(slots),
    parameter integer FIXED_PROCESS_CYCLES = 19  // GCA's own flat, deterministic processing window
)
(input clk,
input rst,
input input_enable, //from sipo
input profiler_mode,
input [31:0] profiler_data,
input [word_count_width-1:0] sw,
input [(slots*data_width-1):0] read_data,
output reg eoc,
output reg batch_valid,                       // 1-clk pulse: mem_gca now holds a freshly captured block
output [(slots*data_width-1):0] result_bus,   // mem_gca flattened, for UART read-back
output [7:0] anode,
output [6:0] seg,
output [15:0] led);

localparam IDLE          = 2'd0;
localparam SEND_EOC      = 2'd1;
localparam CAPTURE_DATA  = 2'd2;
localparam PROCESS_DELAY = 2'd3;  // fixed FIXED_PROCESS_CYCLES-cycle pad after capture

reg [1:0] state;
reg [data_width-1:0] mem_gca [0:slots-1];

// input_enable must be observed high for a confirmed cycle before it's
// trusted enough to even START the handshake -- protects against a
// spurious pulse being mistaken for a real batch-ready signal.
reg [1:0] ie_stable_cnt;
wire ie_confirmed = (ie_stable_cnt == 1'd1) && input_enable;
always @(posedge clk) begin
    if (rst) begin
        ie_stable_cnt <= 0;
    end else if (input_enable) begin
        if (ie_stable_cnt < 1'd1) ie_stable_cnt <= ie_stable_cnt + 1'b1;
    end else begin
        ie_stable_cnt <= 0;
    end
end

reg [1:0] hold_cnt;

// Detect output_enable's FALLING edge -- the one cycle SIPO guarantees
// read_data holds the freshly-copied batch.
reg input_enable_d;
always @(posedge clk) begin
    if (rst) input_enable_d <= 1'b0;
    else     input_enable_d <= input_enable;
end
wire input_enable_falling = input_enable_d && !input_enable;

// Fixed processing-time counter, used only in PROCESS_DELAY
reg [4:0] proc_cnt;

genvar gi;
generate
    for (gi = 0; gi < slots; gi = gi + 1) begin : flat
        assign result_bus[gi*data_width +: data_width] = mem_gca[gi];
    end
endgenerate

integer i;
always @(posedge clk) begin
    batch_valid <= 1'b0;
    if (rst) begin
        state    <= IDLE;
        eoc      <= 1'b0;
        hold_cnt <= 0;
        proc_cnt <= 0;
        for (i = 0; i < slots; i = i + 1)
            mem_gca[i] <= {data_width{1'b0}};
    end else begin
        case (state)

            IDLE: begin
                eoc      <= 1'b0;
                hold_cnt <= 0;
                if (ie_confirmed) begin
                    state <= SEND_EOC;
                end
            end

            SEND_EOC: begin
                eoc <= 1'b1;
                if (hold_cnt < 2'd2) begin
                    hold_cnt <= hold_cnt + 1'b1;
                end else begin
                    state <= CAPTURE_DATA;
                end
            end

            CAPTURE_DATA: begin
                eoc <= 1'b1; // keep asserting -- PIPO is still working through its copy+return-to-IDLE
                if (input_enable_falling) begin
                    for (i = 0; i < slots; i = i + 1)
                        mem_gca[i] <= read_data[(i*data_width) +: data_width];
                    eoc      <= 1'b0;
                    proc_cnt <= 0;
                    batch_valid <= 1'b1;
                    state    <= PROCESS_DELAY;
                end
            end

            // Flat, fixed-duration processing window -- deliberately
            // decoupled from how long SIPO/upstream took. Once it elapses,
            // GCA automatically returns to IDLE and eoc goes back high --
            // no manual step, no button, no held "view" state. mem_gca[]
            // is left populated (not cleared) so the display keeps showing
            // the last captured batch right up until the next one lands.
            PROCESS_DELAY: begin
                if (proc_cnt < FIXED_PROCESS_CYCLES - 1) begin
                    proc_cnt <= proc_cnt + 1'b1;
                end else begin
                    state <= IDLE;
                end
            end

            default: begin
                state <= IDLE;
                eoc   <= 1'b0;
            end
        endcase
    end
end

// LED Mapping
assign led[0] = (state == IDLE);
assign led[1] = (state == SEND_EOC);
assign led[2] = (state == CAPTURE_DATA);
assign led[3] = (state == PROCESS_DELAY);
assign led[4] = input_enable;
assign led[5] = input_enable_falling;
assign led[6] = eoc;
assign led[15:7] = 9'b0;

reg [data_width-1:0] display_data;
    always @(*) begin
        if (profiler_mode) begin
            display_data = profiler_data;
        end else if (sw < slots) begin
            display_data = mem_gca[sw];
        end else begin
            display_data = 32'hFFFFFFFF; 
        end
    end

seven_seg_drive display_inst (
    .clk(clk),
    .data_in(display_data),
    .anode(anode),
    .seg(seg)
);      

endmodule