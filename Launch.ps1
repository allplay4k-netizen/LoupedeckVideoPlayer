$repo = Join-Path $HOME "Documents\loupedeck-video-player"
New-Item -ItemType Directory -Force -Path $repo | Out-Null

@'
import os, sys, time, struct, tempfile, subprocess
import serial, serial.tools.list_ports, cv2, numpy as np, pygame, imageio_ffmpeg

# 1. Open native Windows Explorer file picker with proper Open / Cancel buttons
ps_dialog = (
    "Add-Type -AssemblyName System.Windows.Forms; "
    "$f = New-Object System.Windows.Forms.OpenFileDialog; "
    "$f.Title = 'Select a video to play on Loupedeck'; "
    "$f.InitialDirectory = [Environment]::GetFolderPath('UserProfile') + '\\Downloads'; "
    "$f.Filter = 'Video Files (*.mp4;*.mkv;*.mov;*.avi;*.webm)|*.mp4;*.mkv;*.mov;*.avi;*.webm|All Files (*.*)|*.*'; "
    "if ($f.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Write-Output $f.FileName }"
)
res = subprocess.run(["powershell", "-NoProfile", "-STA", "-Command", ps_dialog], capture_output=True, text=True)
video_path = res.stdout.strip()

if not video_path or not os.path.isfile(video_path):
    print("No video selected. Exiting.")
    sys.exit(0)

print(f"\nPreparing '{os.path.basename(video_path)}'...")

# 2. Extract audio for headphone playback
temp_mp3 = os.path.join(tempfile.gettempdir(), f"ld_audio_{os.getpid()}.mp3")
ffmpeg_exe = imageio_ffmpeg.get_ffmpeg_exe()
subprocess.run(
    [ffmpeg_exe, "-y", "-i", video_path, "-vn", "-acodec", "libmp3lame", "-q:a", "4", temp_mp3],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
)

# 3. Connect to Loupedeck
port_name = next((p.device for p in serial.tools.list_ports.comports() if p.vid in (0x2EC2, 0x1532) or "loupedeck" in (p.description or "").lower()), None)
if not port_name:
    print("Loupedeck not found. Make sure it is plugged in.")
    sys.exit(1)

print(f"Connection established on {port_name}. Slicing and playing video (Ctrl+C to stop)...")
ser = serial.Serial(port_name, baudrate=460800, timeout=0.02, write_timeout=1)

ser.write(b"GET /index.html HTTP/1.1\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
time.sleep(0.2)
ser.read_all()

def send_ws(payload: bytes):
    n = len(payload)
    if n < 126:
        hdr = struct.pack("!BB4s", 0x82, 0x80 | n, b"\x00\x00\x00\x00")
    elif n < 65536:
        hdr = struct.pack("!BBH4s", 0x82, 0x80 | 126, n, b"\x00\x00\x00\x00")
    else:
        hdr = struct.pack("!BBQ4s", 0x82, 0x80 | 127, n, b"\x00\x00\x00\x00")
    ser.write(hdr + payload)

send_ws(b"\x04\x09\x01\x0a")
time.sleep(0.03)
ser.read_all()

TARGET_W, TARGET_H = 360, 270
cap = cv2.VideoCapture(video_path)
src_fps = cap.get(cv2.CAP_PROP_FPS) or 30.0

pygame.mixer.init()
has_audio = os.path.exists(temp_mp3) and os.path.getsize(temp_mp3) > 0
if has_audio:
    pygame.mixer.music.load(temp_mp3)
    pygame.mixer.music.play()

fb_header = b"\xFF\x10\x02\x00\x4D" + struct.pack(">HHHH", 60, 0, TARGET_W, TARGET_H)
refresh   = b"\x05\x0F\x03\x00\x4D"

start_time = time.perf_counter()
current_frame = 0

try:
    while cap.isOpened():
        if has_audio:
            pos_ms = pygame.mixer.music.get_pos()
            if pos_ms < 0:
                break
        else:
            pos_ms = (time.perf_counter() - start_time) * 1000.0

        target_frame = int((pos_ms / 1000.0) * src_fps)

        if target_frame <= current_frame:
            time.sleep(0.005)
            continue

        while current_frame < target_frame - 1:
            cap.grab()
            current_frame += 1

        ret, frame = cap.read()
        current_frame += 1
        if not ret:
            break

        sliced = cv2.resize(frame, (TARGET_W, TARGET_H), interpolation=cv2.INTER_NEAREST)
        b = (sliced[:, :, 0].astype(np.uint16) >> 3)
        g = (sliced[:, :, 1].astype(np.uint16) >> 2) << 5
        r = (sliced[:, :, 2].astype(np.uint16) >> 3) << 11
        rgb565 = (r | g | b).astype("<u2").tobytes()

        send_ws(fb_header + rgb565)
        send_ws(refresh)
        ser.flush()
        ser.read(ser.in_waiting or 5)
except KeyboardInterrupt:
    print("\nPlayback interrupted by user.")
finally:
    if has_audio:
        pygame.mixer.music.stop()
        pygame.mixer.quit()
    cap.release()

    # Clear screen to black and send WebSocket Close frame (0x88) so device doesn't freeze
    try:
        black_screen = b"\x00\x00" * (480 * 270)
        clear_hdr = b"\xFF\x10\x02\x00\x4D" + struct.pack(">HHHH", 0, 0, 480, 270)
        send_ws(clear_hdr + black_screen)
        send_ws(refresh)
        ser.flush()
        time.sleep(0.05)
        ser.write(b"\x88\x80\x00\x00\x00\x00")
        ser.flush()
        time.sleep(0.1)
        ser.close()
    except Exception:
        pass

    if os.path.exists(temp_mp3):
        try:
            os.remove(temp_mp3)
        except OSError:
            pass

    # Relaunch official Loupedeck software automatically so normal buttons return
    print("Restoring Loupedeck software...")
    ld_paths = [
        r"C:\Program Files\Loupedeck\Loupedeck2\Loupedeck2.exe",
        r"C:\Program Files (x86)\Loupedeck\Loupedeck2\Loupedeck2.exe",
        os.path.expandvars(r"%LocalAppData%\Loupedeck\Loupedeck2\Loupedeck2.exe"),
    ]
    for path in ld_paths:
        if os.path.exists(path):
            subprocess.Popen([path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            break
    print("Finished.")
'@ | Set-Content .\play_loupedeck_video.py

Copy-Item .\play_loupedeck_video.py "$repo\play_loupedeck_video.py" -Force
Get-Process | Where-Object { $_.Name -match "Loupedeck|Logi" } | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 700
.\ld_env\Scripts\python.exe .\play_loupedeck_video.py
