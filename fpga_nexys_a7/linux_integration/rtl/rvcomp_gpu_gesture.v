`timescale 1ns/1ps
// Linux RGB332 framebuffer for the left 320x480 half of a VGA display.
module rvcomp_gpu_gesture (
    input wire [2:0] gesture_digit,
    input wire [15:0] camera_pixel, input wire camera_valid,
    output wire [14:0] camera_address, output wire frame_tick,
    input wire bus_clk, input wire pixel_clk, input wire reset,
    input wire write_enable, input wire [16:0] address,
    input wire [31:0] write_data, input wire [3:0] write_strobe,
    output reg [31:0] read_data,
    output reg [3:0] vga_r, vga_g, vga_b,
    output reg vga_hsync, vga_vsync
);
    localparam integer WIDTH = 160;
    localparam integer HEIGHT = 240;
    (* ram_style = "block" *) reg [31:0] pixels [0:WIDTH*HEIGHT/4-1];
    reg [9:0] hcount;
    reg [9:0] vcount;
    wire [8:0] pixel_x = hcount[9:1];
    wire [8:0] pixel_y = vcount[9:1];
    wire [14:0] word_address = pixel_y * 15'd40 + pixel_x[8:2];
    reg [31:0] video_word;
    reg [1:0] video_lane;
    reg video_active, camera_active, gesture_pixel, hsync_next, vsync_next;
    reg [4:0] glyph;
    wire [2:0] glyph_x = (hcount - 10'd464) >> 3;
    wire [2:0] glyph_y = (vcount - 10'd32) >> 3;
    wire glyph_area = gesture_digit != 0 && hcount >= 464 && hcount < 504 && vcount >= 32 && vcount < 88;
    always @* begin
        glyph=0;
        case (gesture_digit)
            1: case(glyph_y) 0:glyph=5'b00100; 1:glyph=5'b01100; 2,3,4,5:glyph=5'b00100; 6:glyph=5'b01110; endcase
            2: case(glyph_y) 0:glyph=5'b01110; 1,2:glyph=5'b00001; 3:glyph=5'b00110; 4:glyph=5'b01000; 5:glyph=5'b10000; 6:glyph=5'b11111; endcase
            3: case(glyph_y) 0,3,6:glyph=5'b11110; 1,2,4,5:glyph=5'b00001; endcase
            4: case(glyph_y) 0,1,2:glyph=5'b10010; 3:glyph=5'b11111; 4,5,6:glyph=5'b00010; endcase
            5: case(glyph_y) 0,3,6:glyph=5'b11111; 1,2:glyph=5'b10000; 4,5:glyph=5'b00001; endcase
        endcase
    end
    wire camera_area = hcount >= 320 && hcount < 640 && vcount >= 120 && vcount < 360;
    wire [8:0] camera_x = (hcount - 10'd320) >> 1;
    wire [8:0] camera_y = (vcount - 10'd120) >> 1;
    assign camera_address = (9'd119 - camera_y) * 15'd160 + camera_x;
    assign frame_tick = hcount == 0 && vcount == 0;
    reg [7:0] color;
    integer lane;

    always @(posedge bus_clk) begin
        read_data <= pixels[address[16:2]];
        if (write_enable) begin
            for (lane = 0; lane < 4; lane = lane + 1) begin
                if (write_strobe[lane]) pixels[address[16:2]][8*lane +: 8] <= write_data[8*lane +: 8];
            end
        end
    end
    always @* begin
        case (video_lane)
            2'd0: color = video_word[7:0];
            2'd1: color = video_word[15:8];
            2'd2: color = video_word[23:16];
            2'd3: color = video_word[31:24];
        endcase
    end
    always @(posedge pixel_clk) begin
        if (reset) begin
            hcount <= 0; vcount <= 0;
            video_active <= 0; camera_active <= 0; gesture_pixel <= 0; hsync_next <= 1; vsync_next <= 1;
            vga_hsync <= 1; vga_vsync <= 1; vga_r <= 0; vga_g <= 0; vga_b <= 0;
            video_lane <= 0; video_word <= 0;
        end else begin
            if (hcount == 799) begin
                hcount <= 0;
                if (vcount == 524) vcount <= 0;
                else vcount <= vcount + 1'b1;
            end else hcount <= hcount + 1'b1;
            if (hcount < 320 && vcount < 480) video_word <= pixels[word_address];
            video_lane <= pixel_x[1:0];
            video_active <= hcount < 320 && vcount < 480;
            camera_active <= camera_area;
            gesture_pixel <= glyph_area && glyph[4-glyph_x];
            hsync_next <= !(hcount >= 656 && hcount < 752);
            vsync_next <= !(vcount >= 490 && vcount < 492);
            vga_hsync <= hsync_next;
            vga_vsync <= vsync_next;
            if (gesture_pixel) begin vga_r <= 4'hf; vga_g <= 4'hf; vga_b <= 0; end
            else if (video_active) begin
                vga_r <= {color[7:5], color[7]};
                vga_g <= {color[4:2], color[4]};
                vga_b <= {color[1:0], color[1:0]};
            end else if (camera_active && camera_valid) begin
                vga_r <= camera_pixel[15:12];
                vga_g <= camera_pixel[10:7];
                vga_b <= camera_pixel[4:1];
            end else begin vga_r <= 0; vga_g <= 0; vga_b <= 0; end
        end
    end
endmodule

