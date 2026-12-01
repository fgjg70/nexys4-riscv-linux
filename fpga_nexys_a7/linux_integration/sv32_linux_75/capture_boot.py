import serial, time, sys
with serial.Serial('COM20',115200,timeout=0.5) as s, open(sys.argv[1],'wb',buffering=0) as out:
    end=time.monotonic()+90
    while time.monotonic()<end:
        data=s.read(4096)
        if data:
            out.write(data)
            print(data.decode('ascii',errors='replace'),end='',flush=True)
