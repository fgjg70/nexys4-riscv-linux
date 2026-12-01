`timescale 1ns/1ps
module tb_ps2_text_input;
  reg clk=0, reset=1, ps2_clk=1, ps2_data=1, ready=0;
  wire valid; wire [7:0] data;
  wire [31:0] debug_status;
  always #5 clk=~clk;
  ps2_text_input dut(.clk(clk),.reset(reset),.ps2_clk(ps2_clk),.ps2_data(ps2_data),
    .valid(valid),.ready(ready),.data(data),.debug_status(debug_status));
  task send_bit(input value);
    begin ps2_data=value; #200; ps2_clk=0; #300; ps2_clk=1; #200; end
  endtask
  task send_byte(input [7:0] value);
    integer i;
    begin
      send_bit(0);
      for(i=0;i<8;i=i+1) send_bit(value[i]);
      send_bit(~^value); send_bit(1); ps2_data=1; #1000;
    end
  endtask
  task release_key(input [7:0] code);
    begin send_byte(8'hf0); send_byte(code); end
  endtask
  task release_extended(input [7:0] code);
    begin send_byte(8'he0); send_byte(8'hf0); send_byte(code); end
  endtask
  task expect_byte(input [7:0] expected);
    begin
      #200;
      if (!valid || data !== expected) begin
        $display("FAIL expected %h, got %h valid %b", expected, data, valid); $fatal;
      end
      ready=1; #10; ready=0; #20;
    end
  endtask
  task expect_no_byte;
    begin #200; if (valid) begin $display("FAIL unexpected byte %h",data); $fatal; end end
  endtask
  initial begin
    #40; reset=0; #100;
    send_byte(8'h1c); expect_byte("a");
    release_key(8'h1c); expect_no_byte();
    send_byte(8'h12); send_byte(8'h59); release_key(8'h12);
    send_byte(8'h1c); expect_byte("A");
    release_key(8'h59); send_byte(8'h16); expect_byte("1");
    send_byte(8'h14); send_byte(8'he0); send_byte(8'h14);
    release_key(8'h14); send_byte(8'h21); expect_byte(8'h03);
    send_byte(8'h29); expect_byte(8'h00);
    send_byte(8'he0); send_byte(8'h75);
    expect_byte(8'h1b); expect_byte("["); expect_byte("1"); expect_byte(";"); expect_byte("5"); expect_byte("A");
    release_extended(8'h14);
    send_byte(8'h58); send_byte(8'h58); send_byte(8'h1c); expect_byte("A");
    release_key(8'h58); send_byte(8'h58); release_key(8'h58);
    send_byte(8'h1c); expect_byte("a");
    send_byte(8'h11); send_byte(8'h22); expect_byte(8'h1b); expect_byte("x"); release_key(8'h11);
    send_byte(8'he0); send_byte(8'h6b); expect_byte(8'h1b); expect_byte("["); expect_byte("D");
    release_extended(8'h6b); expect_no_byte();
    send_byte(8'h14); send_byte(8'h11); send_byte(8'he0); send_byte(8'h71);
    expect_byte(8'h1b); expect_byte("["); expect_byte("3"); expect_byte(";"); expect_byte("7"); expect_byte("~");
    release_key(8'h14); release_key(8'h11);
    send_byte(8'he1); send_byte(8'h14); send_byte(8'h77); send_byte(8'he1);
    send_byte(8'hf0); send_byte(8'h14); send_byte(8'hf0); send_byte(8'h77);
    send_byte(8'h21); expect_byte("c"); expect_no_byte();
    $display("PASS keyboard state machine, combinations, navigation and FIFO"); $finish;
  end
endmodule
