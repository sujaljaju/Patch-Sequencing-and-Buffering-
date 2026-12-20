module top_module #(
    parameter integer NUM_WORDS = 80,
    parameter integer ADDR_WIDTH = $clog2(NUM_WORDS),
    parameter integer DATA_WIDTH = 32
)(
    input  clk,
    input  reset,
    input  rx,
    input  [15:0] sw,     // sw[15:14]=LED mux, sw[13]=Profiler Mode, sw[6:0]=Address (sw[3:0]=Profiler Channel when in profiler mode)
    input  rst_view_btn,  // NOTE: no longer used by GCA (its cycle is now fully automatic) -- kept as a spare input for now
    output tx,
    output [7:0] anode,
    output [6:0] seg,
    output [15:0] led 
);

    wire [(NUM_WORDS*DATA_WIDTH)-1:0] data_out_interconnect;
    wire push_interconnect;
    wire ready_interconnect;
    wire output_enable_interconnect; 
    wire [(NUM_WORDS*DATA_WIDTH)-1:0] parallel_read_data; 
    wire gca_eoc; 
    wire [2559:0] fifo_data_interconnect;
    wire [15:0] word_count_interconnect;
    wire gca_batch_valid;
    wire [(NUM_WORDS*DATA_WIDTH)-1:0] gca_result_bus;
    wire send_request_interconnect;
    wire data_request_interconnect;

    // LED Multiplexer Wires
    wire [15:0] psa_leds;
    wire [15:0] sipo_leds;
    wire [15:0] gca_leds;

    assign led = (sw[15:14] == 2'b10) ? gca_leds :
                 (sw[15:14] == 2'b01) ? sipo_leds : 
                 psa_leds;

    // ================================================================
    // HARDWARE PROFILER
    // free_counter is 32-bit, ticking every clock (10 ns @ 100 MHz).
    // All raw timestamp/duration values are in clock ticks.
    //
    // GCA runs automatically. Live profiler values are kept separate from
    // the snapshots latched when a batch completes, so the displayed timing
    // values remain consistent for the most recently completed batch.
    // ================================================================

    reg [31:0] free_counter;
    always @(posedge clk) begin
        if (reset) free_counter <= 32'd0;
        else       free_counter <= free_counter + 1'b1;
    end

    // ---------------- LIVE rise/fall timestamps (continuously updating) ----------------
    reg push_d, oe_d, eoc_d, ready_d;
    reg [31:0] live_ts_push_rise,  live_ts_push_fall;
    reg [31:0] live_ts_oe_rise,    live_ts_oe_fall;
    reg [31:0] live_ts_eoc_rise,   live_ts_eoc_fall;
    reg [31:0] live_ts_ready_rise, live_ts_ready_fall;

    always @(posedge clk) begin
        if (reset) begin
            push_d <= 1'b0; oe_d <= 1'b0; eoc_d <= 1'b0; ready_d <= 1'b0;
            live_ts_push_rise  <= 0; live_ts_push_fall  <= 0;
            live_ts_oe_rise    <= 0; live_ts_oe_fall    <= 0;
            live_ts_eoc_rise   <= 0; live_ts_eoc_fall   <= 0;
            live_ts_ready_rise <= 0; live_ts_ready_fall <= 0;
        end else begin
            push_d  <= push_interconnect;
            oe_d    <= output_enable_interconnect;
            eoc_d   <= gca_eoc;
            ready_d <= ready_interconnect;

            if (push_interconnect  && !push_d)  live_ts_push_rise  <= free_counter;
            if (!push_interconnect && push_d)   live_ts_push_fall  <= free_counter;

            if (output_enable_interconnect  && !oe_d) live_ts_oe_rise <= free_counter;
            if (!output_enable_interconnect && oe_d)  live_ts_oe_fall <= free_counter;

            if (gca_eoc  && !eoc_d) live_ts_eoc_rise <= free_counter;
            if (!gca_eoc && eoc_d)  live_ts_eoc_fall <= free_counter;

            if (ready_interconnect  && !ready_d) live_ts_ready_rise <= free_counter;
            if (!ready_interconnect && ready_d)  live_ts_ready_fall <= free_counter;
        end
    end

    // ---------------- LIVE phase durations (continuously updating) ----------------
    localparam PSA_FETCH_STREAM_DATA = 5'd2;
    localparam PSA_PUSH_TO_SIPO      = 5'd4;
    localparam SIPO_GET_DATA     = 2'd1;   // matches sipo.v's localparam
    localparam SIPO_SEND_DATA    = 2'd2;   // matches sipo.v's localparam
    localparam GCA_SEND_EOC      = 2'd1;   // matches gca.v's localparam
    localparam GCA_PROCESS_DELAY = 2'd3;   // matches gca.v's localparam
    localparam GCA_IDLE          = 2'd0;   // matches gca.v's localparam

    reg [4:0] psa_state_d;
    reg [1:0] sipo_state_d;
    reg [1:0] gca_state_d;

    reg [31:0] t_rx_enter,       live_rx_data_duration;
    reg [31:0] t_stream_enter,   live_stream_duration;
    reg [31:0] t_getdata_enter,  live_sipo_fill_duration;
    reg [31:0] t_senddata_enter, live_sipo_send_duration;
    reg [31:0] t_gca_enter,      live_gca_process_duration;

    always @(posedge clk) begin
        if (reset) begin
            psa_state_d  <= 5'd0;
            sipo_state_d <= 2'd0;
            gca_state_d  <= 2'd0;
            t_rx_enter <= 0; live_rx_data_duration <= 0;
            t_stream_enter <= 0; live_stream_duration <= 0;
            t_getdata_enter <= 0; live_sipo_fill_duration <= 0;
            t_senddata_enter <= 0; live_sipo_send_duration <= 0;
            t_gca_enter <= 0; live_gca_process_duration <= 0;
        end else begin
            psa_state_d  <= psa_inst.state;
            sipo_state_d <= sipo_inst.state;
            gca_state_d  <= gca_inst.state;

            if (psa_inst.state == PSA_FETCH_STREAM_DATA && psa_state_d != PSA_FETCH_STREAM_DATA)
                t_rx_enter <= free_counter;
            if (psa_inst.state != PSA_FETCH_STREAM_DATA && psa_state_d == PSA_FETCH_STREAM_DATA)
                live_rx_data_duration <= free_counter - t_rx_enter;

            if (psa_inst.state == PSA_PUSH_TO_SIPO && psa_state_d != PSA_PUSH_TO_SIPO)
                t_stream_enter <= free_counter;
            if (psa_inst.state != PSA_PUSH_TO_SIPO && psa_state_d == PSA_PUSH_TO_SIPO)
                live_stream_duration <= free_counter - t_stream_enter;

            if (sipo_inst.state == SIPO_GET_DATA && sipo_state_d != SIPO_GET_DATA)
                t_getdata_enter <= free_counter;
            if (sipo_inst.state != SIPO_GET_DATA && sipo_state_d == SIPO_GET_DATA)
                live_sipo_fill_duration <= free_counter - t_getdata_enter;

            if (sipo_inst.state == SIPO_SEND_DATA && sipo_state_d != SIPO_SEND_DATA)
                t_senddata_enter <= free_counter;
            if (sipo_inst.state != SIPO_SEND_DATA && sipo_state_d == SIPO_SEND_DATA)
                live_sipo_send_duration <= free_counter - t_senddata_enter;

            // GCA SEND_EOC -> (back to IDLE via PROCESS_DELAY): GCA's own total handling time
            if (gca_inst.state == GCA_SEND_EOC && gca_state_d != GCA_SEND_EOC)
                t_gca_enter <= free_counter;
            if (gca_inst.state == GCA_IDLE && gca_state_d == GCA_PROCESS_DELAY)
                live_gca_process_duration <= free_counter - t_gca_enter;
        end
    end

    // ---------------- SNAPSHOT: freeze a consistent, single-batch copy ----------------
    // Triggers the instant GCA finishes a batch (PROCESS_DELAY -> IDLE).
    // Everything below holds its value until the NEXT such trigger, so a
    // fast-following batch (GCA is automatic now, no button gate) can't
    // corrupt telemetry that's still waiting to be sent.
    wire telemetry_ready = (gca_inst.state == GCA_IDLE) && (gca_state_d == GCA_PROCESS_DELAY);

    reg [31:0] snap_ts_push_rise,  snap_ts_push_fall;
    reg [31:0] snap_ts_oe_rise,    snap_ts_oe_fall;
    reg [31:0] snap_ts_eoc_rise,   snap_ts_eoc_fall;
    reg [31:0] snap_ts_ready_rise, snap_ts_ready_fall;
    reg [31:0] snap_rx_data_duration;
    reg [31:0] snap_stream_duration;
    reg [31:0] snap_sipo_fill_duration;
    reg [31:0] snap_sipo_send_duration;
    reg [31:0] snap_gca_process_duration;

    always @(posedge clk) begin
        if (reset) begin
            snap_ts_push_rise  <= 0; snap_ts_push_fall  <= 0;
            snap_ts_oe_rise    <= 0; snap_ts_oe_fall    <= 0;
            snap_ts_eoc_rise   <= 0; snap_ts_eoc_fall   <= 0;
            snap_ts_ready_rise <= 0; snap_ts_ready_fall <= 0;
            snap_rx_data_duration    <= 0;
            snap_stream_duration     <= 0;
            snap_sipo_fill_duration  <= 0;
            snap_sipo_send_duration  <= 0;
            snap_gca_process_duration <= 0;
        end else if (telemetry_ready) begin
            snap_ts_push_rise  <= live_ts_push_rise;  snap_ts_push_fall  <= live_ts_push_fall;
            snap_ts_oe_rise    <= live_ts_oe_rise;    snap_ts_oe_fall    <= live_ts_oe_fall;
            snap_ts_eoc_rise   <= live_ts_eoc_rise;   snap_ts_eoc_fall   <= live_ts_eoc_fall;
            snap_ts_ready_rise <= live_ts_ready_rise; snap_ts_ready_fall <= live_ts_ready_fall;
            snap_rx_data_duration    <= live_rx_data_duration;
            snap_stream_duration     <= live_stream_duration;
            snap_sipo_fill_duration  <= live_sipo_fill_duration;
            snap_sipo_send_duration  <= live_sipo_send_duration;
            // NOTE: live_gca_process_duration for THIS batch is computed on
            // this exact same edge (see block above) and is only valid the
            // cycle AFTER it's set -- so we compute it directly here instead
            // of reading the (still-stale, about-to-update) live register.
            snap_gca_process_duration <= free_counter - t_gca_enter;
        end
    end

    // ---------------- Profiler channel select (sw[3:0], active when sw[13]=1) ----------------
    // Frozen, single-batch-consistent snapshot values (channels 1-13);
    // channels 0/14/15 stay live for real-time debug.
    wire [31:0] profiler_data =
        (sw[3:0] == 4'd0)  ? free_counter                          :
        (sw[3:0] == 4'd1)  ? snap_ts_push_rise                     :
        (sw[3:0] == 4'd2)  ? snap_ts_push_fall                     :
        (sw[3:0] == 4'd3)  ? snap_ts_oe_rise                       :
        (sw[3:0] == 4'd4)  ? snap_ts_oe_fall                       :
        (sw[3:0] == 4'd5)  ? snap_ts_eoc_rise                      :
        (sw[3:0] == 4'd6)  ? snap_ts_eoc_fall                      :
        (sw[3:0] == 4'd7)  ? snap_ts_ready_rise                    :
        (sw[3:0] == 4'd8)  ? snap_ts_ready_fall                    :
        (sw[3:0] == 4'd9)  ? snap_rx_data_duration                 :
        (sw[3:0] == 4'd10) ? snap_stream_duration                  :
        (sw[3:0] == 4'd11) ? snap_sipo_fill_duration                :
        (sw[3:0] == 4'd12) ? snap_sipo_send_duration                :
        (sw[3:0] == 4'd13) ? snap_gca_process_duration              :
        (sw[3:0] == 4'd14) ? {27'd0, psa_inst.state}                :
        (sw[3:0] == 4'd15) ? {30'd0, gca_inst.state}                :
        32'hFFFFFFFF;

    // ================================================================
    // MODULE INSTANTIATIONS
    // ================================================================

    bram_controller #(
        .MAX_WORDS(NUM_WORDS)
    ) bram_controller_inst (
        .clk(clk),
        .rst(reset),
        .rx(rx),
        .data_request(data_request_interconnect),
        .rx_dv(),
        .data_out(fifo_data_interconnect),
        .word_count(word_count_interconnect),
        .send_request(send_request_interconnect),
        .gca_batch_valid(gca_batch_valid),
        .gca_result(gca_result_bus),
        .tx(tx)
    );

    psa #(
        .data_width(DATA_WIDTH),
        .NUM_WORDS(NUM_WORDS),
        .ADDR_WIDTH(ADDR_WIDTH)
    ) psa_inst (
        .clk(clk),                       
        .rst(reset),
        .fifo_data_in(fifo_data_interconnect),
        .word_count_in(word_count_interconnect),
        .send_request(send_request_interconnect),
        .ready(ready_interconnect),
        .data_request(data_request_interconnect),
        .led(psa_leds),              
        .data_out(data_out_interconnect),     
        .push(push_interconnect)              
    );

    SIPO_buffer #(
        .data_width(DATA_WIDTH),
        .slots(NUM_WORDS),
        .word_count_width(ADDR_WIDTH)
    ) sipo_inst (
        .clk(clk),
        .rst(reset),
        .write_data(data_out_interconnect),   
        .push(push_interconnect),             
        .eoc(gca_eoc),                         
        .read_data(parallel_read_data),       
        .output_enable(output_enable_interconnect), 
        .ready(ready_interconnect),           
        .led(sipo_leds)                       
    );

    gca #(
        .data_width(DATA_WIDTH),
        .slots(NUM_WORDS),
        .word_count_width(ADDR_WIDTH),
        .FIXED_PROCESS_CYCLES(19)
    ) gca_inst (
        .clk(clk),
        .rst(reset),
        .input_enable(output_enable_interconnect), 
        .sw(sw[ADDR_WIDTH-1:0]),
        .profiler_mode(sw[13]),
        .profiler_data(profiler_data),
        .read_data(parallel_read_data),       
        .eoc(gca_eoc),                         
        .batch_valid(gca_batch_valid),
        .result_bus(gca_result_bus),
        .anode(anode),                        
        .seg(seg),                            
        .led(gca_leds)
    );

endmodule