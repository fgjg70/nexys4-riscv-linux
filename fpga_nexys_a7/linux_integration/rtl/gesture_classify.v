`timescale 1ns/1ps
// Read the 4x4 detector output and choose the most confident hand class.
module gesture_classify (
    input wire clk, reset, done,
    input wire signed [31:0] result_data,
    output reg [8:0] result_address,
    output reg acknowledge,
    output reg [2:0] digit
);
    localparam IDLE=0, OBJECT_SET=1, OBJECT_WAIT=2, OBJECT_READ=3,
        CLASS_SET=4, CLASS_WAIT=5, CLASS_READ=6, FINAL=7, ACK=8;
    reg [3:0] state, cell_index, best_cell;
    reg [2:0] class_index, best_digit;
    reg signed [31:0] best_object, best_class, second_class;
    wire signed [32:0] class_margin = $signed({best_class[31],best_class}) - $signed({second_class[31],second_class});
    always @(posedge clk) begin
        if (reset) begin
            state<=IDLE; cell_index<=0; best_cell<=0; class_index<=0; best_digit<=0;
            best_object<=32'sh80000000; best_class<=32'sh80000000;
            second_class<=32'sh80000000; result_address<=0; acknowledge<=0; digit<=0;
        end else begin
            acknowledge<=0;
            case(state)
                IDLE: if(done) begin
                    cell_index<=0; best_cell<=0; best_object<=32'sh80000000; state<=OBJECT_SET;
                end
                OBJECT_SET: begin result_address<=cell_index * 9'd27; state<=OBJECT_WAIT; end
                OBJECT_WAIT: state<=OBJECT_READ;
                OBJECT_READ: begin
                    if(result_data>best_object) begin best_object<=result_data; best_cell<=cell_index; end
                    if(cell_index==15) begin
                        class_index<=0; best_digit<=0; best_class<=32'sh80000000;
                        second_class<=32'sh80000000; state<=CLASS_SET;
                    end else begin cell_index<=cell_index+1'b1; state<=OBJECT_SET; end
                end
                CLASS_SET: begin result_address<=best_cell * 9'd27 + 9'd8 + class_index; state<=CLASS_WAIT; end
                CLASS_WAIT: state<=CLASS_READ;
                CLASS_READ: begin
                    if(result_data>best_class) begin
                        second_class<=best_class; best_class<=result_data; best_digit<=class_index+1'b1;
                    end else if(result_data>second_class) second_class<=result_data;
                    if(class_index==4) state<=FINAL;
                    else begin class_index<=class_index+1'b1; state<=CLASS_SET; end
                end
                FINAL: begin
                    if(best_object>=72 && class_margin>=24) digit<=best_digit;
                    else digit<=0;
                    acknowledge<=1; state<=ACK;
                end
                ACK: if(!done) state<=IDLE;
                default: state<=IDLE;
            endcase
        end
    end
endmodule

