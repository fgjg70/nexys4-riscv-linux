`timescale 1ns/1ps
module tb_gesture_classify;
reg clk=0, reset=1, done=0;
reg signed [31:0] values[0:431];
reg signed [31:0] result_data;
wire [8:0] address; wire ack; wire [2:0] digit;
integer i;
always #5 clk=~clk;
always @(posedge clk) result_data <= values[address];
gesture_classify dut(.clk(clk),.reset(reset),.done(done),.result_data(result_data),.result_address(address),.acknowledge(ack),.digit(digit));
task run_case(input [2:0] expected);
 begin @(negedge clk); done=1; wait(ack); #1; if(digit !== expected) begin $display("FAIL digit %d expected %d",digit,expected); $fatal; end @(negedge clk); done=0; repeat(3) @(negedge clk); end
endtask
initial begin
 for(i=0;i<432;i=i+1) values[i]=0;
 #20; @(negedge clk); reset=0;
 values[7*27]=100; values[7*27+8]=1; values[7*27+9]=2; values[7*27+10]=90; values[7*27+11]=4; values[7*27+12]=3;
 run_case(3);
 values[7*27+9]=85; run_case(0);
 values[7*27+9]=2; values[7*27]=40; run_case(0);
 $display("PASS gesture 1-5 classification and confidence thresholds"); $finish;
end
endmodule
