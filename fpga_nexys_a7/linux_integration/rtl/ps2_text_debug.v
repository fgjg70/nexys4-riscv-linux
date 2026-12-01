`timescale 1ns/1ps
module ps2_text_debug (
    output wire [31:0] debug_status,
    input wire clk, reset, ps2_clk, ps2_data,
    output wire valid, input wire ready, output wire [7:0] data
);
    ps2_text_input decoder (.clk(clk), .reset(reset), .ps2_clk(ps2_clk),
        .ps2_data(ps2_data), .valid(valid), .ready(ready), .data(data),
        .debug_status(debug_status));
endmodule
