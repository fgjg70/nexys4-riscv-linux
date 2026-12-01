`timescale 1ns/1ps
module gesture_engine (
    input wire clk, reset, configured,
    input wire pixel_write, input wire [14:0] pixel_address,
    input wire [15:0] pixel_data, input wire frame_done,
    output wire [2:0] digit
);
    wire input_write, start, busy, done, acknowledge;
    wire [13:0] input_address;
    wire [7:0] input_data;
    wire [8:0] result_address;
    wire signed [31:0] result_data;
    wire accelerator_reset = reset || !configured;
    vision_snapshot snapshot (
        .clk(clk), .reset(accelerator_reset), .model_select(2'd1), .enabled(configured),
        .busy(busy), .done(done), .pixel_write(pixel_write), .pixel_address(pixel_address),
        .pixel_data(pixel_data), .frame_done(frame_done), .input_write(input_write),
        .input_address(input_address), .input_data(input_data), .start(start)
    );
    vision_npu accelerator (
        .clk(clk), .reset(accelerator_reset), .model_select(2'd1), .input_write(input_write),
        .input_address(input_address), .input_data(input_data), .start(start), .acknowledge(acknowledge),
        .result_address(result_address), .result_data(result_data), .busy(busy), .done(done), .cycles()
    );
    gesture_classify classifier (.clk(clk), .reset(accelerator_reset), .done(done),
        .result_data(result_data), .result_address(result_address), .acknowledge(acknowledge), .digit(digit));
endmodule
