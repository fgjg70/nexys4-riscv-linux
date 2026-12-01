`timescale 1ns/1ps
// Decode set-2 make/break sequences from the board USB-HID bridge.
module ps2_text_input (
    input wire clk, reset, ps2_clk, ps2_data,
    output wire valid, input wire ready, output wire [7:0] data,
    output wire [31:0] debug_status
);
    localparam IDLE=0, BREAK=1, EXTENDED=2, EXTENDED_BREAK=3, EMIT=4, PAUSE=5;
    reg [2:0] state;
    reg [2:0] pause_left;
    reg left_shift, right_shift, left_ctrl, right_ctrl, left_alt, right_alt;
    reg caps, caps_down;
    wire shift = left_shift | right_shift;
    wire ctrl = left_ctrl | right_ctrl;
    wire alt = left_alt | right_alt;
    wire [3:0] modifier = 1 + shift + (alt << 1) + (ctrl << 2);
    wire [7:0] scan;
    wire scan_valid;
    reg [15:0] clock_edges;
    reg [5:0] scan_count;
    reg [7:0] last_scan;
    reg [2:0] clock_sync;
    reg [7:0] fifo [0:31];
    reg [4:0] read_ptr, write_ptr;
    reg [5:0] count;
    reg [63:0] sequence;
    reg [3:0] sequence_left;
    reg [7:0] letter, character;
    reg character_valid;
    wire pop = valid && ready;
    wire push = state == EMIT && (count < 32 || pop);
    assign valid = count != 0;
    assign data = fifo[read_ptr];
    assign debug_status = {clock_edges,last_scan,scan_count,ps2_data,ps2_clk};

    nexys_ps2_keyboard receiver (.clk(clk), .reset(reset), .ps2_clk(ps2_clk),
        .ps2_data(ps2_data), .scan_code(scan), .valid(scan_valid));

    always @* begin
        letter = 0;
        case (scan)
            8'h1c: letter="a"; 8'h32: letter="b"; 8'h21: letter="c";
            8'h23: letter="d"; 8'h24: letter="e"; 8'h2b: letter="f";
            8'h34: letter="g"; 8'h33: letter="h"; 8'h43: letter="i";
            8'h3b: letter="j"; 8'h42: letter="k"; 8'h4b: letter="l";
            8'h3a: letter="m"; 8'h31: letter="n"; 8'h44: letter="o";
            8'h4d: letter="p"; 8'h15: letter="q"; 8'h2d: letter="r";
            8'h1b: letter="s"; 8'h2c: letter="t"; 8'h3c: letter="u";
            8'h2a: letter="v"; 8'h1d: letter="w"; 8'h22: letter="x";
            8'h35: letter="y"; 8'h1a: letter="z";
        endcase
        character = 0;
        character_valid = 1;
        if (letter != 0) begin
            if (ctrl) character = letter - 8'h60;
            else if (shift ^ caps) character = letter - 8'h20;
            else character = letter;
        end else if (ctrl && (scan == 8'h29 || scan == 8'h1e)) character = 0;
        else if (ctrl && scan == 8'h54) character = 8'h1b;
        else if (ctrl && scan == 8'h5d) character = 8'h1c;
        else if (ctrl && scan == 8'h5b) character = 8'h1d;
        else if (ctrl && scan == 8'h36) character = 8'h1e;
        else if (ctrl && scan == 8'h4e) character = 8'h1f;
        else begin
            case (scan)
                8'h16: character=shift ? "!" : "1"; 8'h1e: character=shift ? "@" : "2";
                8'h26: character=shift ? "#" : "3"; 8'h25: character=shift ? "$" : "4";
                8'h2e: character=shift ? "%" : "5"; 8'h36: character=shift ? "^" : "6";
                8'h3d: character=shift ? "&" : "7"; 8'h3e: character=shift ? "*" : "8";
                8'h46: character=shift ? "(" : "9"; 8'h45: character=shift ? ")" : "0";
                8'h0e: character=shift ? "~" : "`"; 8'h4e: character=shift ? "_" : "-";
                8'h55: character=shift ? "+" : "="; 8'h54: character=shift ? "{" : "[";
                8'h5b: character=shift ? "}" : "]"; 8'h5d: character=shift ? "|" : 8'h5c;
                8'h4c: character=shift ? ":" : ";"; 8'h52: character=shift ? 8'h22 : 8'h27;
                8'h41: character=shift ? "<" : ","; 8'h49: character=shift ? ">" : ".";
                8'h4a: character=shift ? "?" : "/"; 8'h29: character=8'h20;
                8'h5a: character=8'h0d; 8'h66: character=8'h7f;
                8'h0d: character=8'h09; 8'h76: character=8'h1b;
                default: character_valid=0;
            endcase
        end
    end

    task emit_bytes(input [63:0] bytes, input [3:0] length);
        begin sequence <= bytes; sequence_left <= length; state <= EMIT; end
    endtask
    task emit_character(input [7:0] c);
        begin
            if (alt) emit_bytes({48'b0,c,8'h1b},2);
            else emit_bytes({56'b0,c},1);
        end
    endtask
    task emit_cursor(input [7:0] final_byte);
        begin
            if (modifier == 1) emit_bytes({40'b0,final_byte,8'h5b,8'h1b},3);
            else emit_bytes({16'b0,final_byte,(8'h30+modifier),8'h3b,8'h31,8'h5b,8'h1b},6);
        end
    endtask
    task emit_navigation(input [7:0] number);
        begin
            if (modifier == 1) emit_bytes({32'b0,8'h7e,number,8'h5b,8'h1b},4);
            else emit_bytes({8'b0,8'h7e,(8'h30+modifier),8'h3b,number,8'h5b,8'h1b},6);
        end
    endtask

    always @(posedge clk) begin
        if (reset) begin
            state<=IDLE; pause_left<=0;
            left_shift<=0; right_shift<=0; left_ctrl<=0; right_ctrl<=0;
            left_alt<=0; right_alt<=0; caps<=0; caps_down<=0;
            sequence<=0; sequence_left<=0; read_ptr<=0; write_ptr<=0; count<=0;
            clock_edges<=0; scan_count<=0; last_scan<=0; clock_sync<=3'b111;
        end else begin
            clock_sync <= {clock_sync[1:0],ps2_clk};
            if (clock_sync[2:1] == 2'b10) clock_edges <= clock_edges+1'b1;
            if (scan_valid) begin scan_count<=scan_count+1'b1; last_scan<=scan; end
            if (push) begin
                fifo[write_ptr] <= sequence[7:0];
                write_ptr <= write_ptr+1'b1;
                sequence <= sequence >> 8;
                sequence_left <= sequence_left-1'b1;
                if (sequence_left == 1) state <= IDLE;
            end
            if (pop) read_ptr <= read_ptr+1'b1;
            case ({push,pop})
                2'b10: count <= count+1'b1;
                2'b01: count <= count-1'b1;
            endcase
            if (scan_valid) begin
                case (state)
                    IDLE: case (scan)
                        8'hf0: state<=BREAK;
                        8'he0: state<=EXTENDED;
                        8'he1: begin state<=PAUSE; pause_left<=7; end
                        8'h12: left_shift<=1;
                        8'h59: right_shift<=1;
                        8'h14: left_ctrl<=1;
                        8'h11: left_alt<=1;
                        8'h58: begin if (!caps_down) caps<=!caps; caps_down<=1; end
                        default: if (character_valid) emit_character(character);
                    endcase
                    BREAK: begin
                        state<=IDLE;
                        case (scan)
                            8'h12: left_shift<=0; 8'h59: right_shift<=0;
                            8'h14: left_ctrl<=0; 8'h11: left_alt<=0;
                            8'h58: caps_down<=0;
                        endcase
                    end
                    EXTENDED: begin
                        state<=IDLE;
                        case (scan)
                            8'hf0: state<=EXTENDED_BREAK;
                            8'h14: right_ctrl<=1; 8'h11: right_alt<=1;
                            8'h75: emit_cursor("A"); 8'h72: emit_cursor("B");
                            8'h74: emit_cursor("C"); 8'h6b: emit_cursor("D");
                            8'h6c: emit_cursor("H"); 8'h69: emit_cursor("F");
                            8'h70: emit_navigation("2"); 8'h71: emit_navigation("3");
                            8'h7d: emit_navigation("5"); 8'h7a: emit_navigation("6");
                            8'h5a: emit_character(8'h0d); 8'h4a: emit_character("/");
                        endcase
                    end
                    EXTENDED_BREAK: begin
                        state<=IDLE;
                        case (scan)
                            8'h14: right_ctrl<=0;
                            8'h11: right_alt<=0;
                        endcase
                    end
                    PAUSE: begin
                        pause_left<=pause_left-1'b1;
                        if (pause_left == 1) state<=IDLE;
                    end
                endcase
            end
        end
    end
endmodule
