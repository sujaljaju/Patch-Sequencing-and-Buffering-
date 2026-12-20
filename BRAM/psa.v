// PSA stand-in: fetch one block from the BRAM controller, push it into the PIPO
// buffer and wait for the buffer to finish with it. One block per request.
module psa #(
    parameter integer data_width = 32,
    parameter integer NUM_WORDS = 80,
    parameter integer ADDR_WIDTH = $clog2(NUM_WORDS)
)(
    input clk,
    input rst,
    input [2559:0] fifo_data_in,
    input [15:0] word_count_in,
    input send_request,            // controller: fifo_data_in is valid, take it
    input ready,                   // PIPO: idle and able to accept a block
    output reg data_request,       // to controller: I want the next block
    output reg [15:0] led,
    output reg [(NUM_WORDS*data_width)-1:0] data_out,
    output reg push
);

    // one-hot, values kept compatible with the constants in top.v (FETCH=2, PUSH=4)
    localparam IDLE               = 4'b0001;
    localparam FETCH_STREAM_DATA  = 4'b0010;
    localparam PUSH_TO_SIPO       = 4'b0100;
    localparam WAIT_SIPO_DONE     = 4'b1000;

    reg [3:0] state = IDLE;

    reg [1:0] ready_stable_cnt = 0;
    wire ready_confirmed = (ready_stable_cnt == 2'd1);
    always @(posedge clk) begin
        if (rst) ready_stable_cnt <= 0;
        else if (ready) begin
            if (ready_stable_cnt < 2'd1) ready_stable_cnt <= ready_stable_cnt + 1'b1;
        end else ready_stable_cnt <= 0;
    end

    always @* begin
        led = 16'd0;
        led[0] = (state == IDLE);
        led[1] = send_request;
        led[2] = (state == FETCH_STREAM_DATA);
        led[3] = (state == WAIT_SIPO_DONE);
        led[4] = (state == PUSH_TO_SIPO);
        led[5] = data_request;
        led[6] = push;
        led[7] = ready;
    end

    always @(posedge clk) begin
        if (rst) begin
            state        <= IDLE;
            data_request <= 1'b0;
            data_out     <= {(NUM_WORDS*data_width){1'b0}};
            push         <= 1'b0;
        end else begin
            case (state)
                // ask for a block; when the controller offers one, take it and drop the request
                IDLE: begin
                    push <= 1'b0;
                    if (send_request && data_request) begin
                        data_out     <= fifo_data_in;
                        data_request <= 1'b0;
                        state        <= FETCH_STREAM_DATA;
                    end else begin
                        data_request <= 1'b1;
                    end
                end

                // wait until the controller has withdrawn its offer
                FETCH_STREAM_DATA: begin
                    if (!send_request) state <= PUSH_TO_SIPO;
                end

                // data_out is stable here; push only when the PIPO is idle, hold until it accepts
                PUSH_TO_SIPO: begin
                    if (!push) begin
                        if (ready_confirmed) push <= 1'b1;
                    end else if (!ready) begin        // PIPO took the block (ready fell)
                        push  <= 1'b0;
                        state <= WAIT_SIPO_DONE;
                    end
                end

                // PIPO has handed the block to the GCA and is idle again
                WAIT_SIPO_DONE: begin
                    if (ready_confirmed) state <= IDLE;
                end

                default: begin
                    state        <= IDLE;
                    data_request <= 1'b0;
                    push         <= 1'b0;
                end
            endcase
        end
    end

endmodule