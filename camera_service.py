#!/usr/bin/env python3
"""
SMT Industrial Dual-Camera Video & Lighting Streaming Service
- Camera 0: MV-CB060-10GM-S-W (GigE Top Mark Camera, 3072x2048)
- Camera 1: MV-CU013-A0UM (USB3 Bottom Fly Camera, 1280x1024)
- Port: 8082
- Features: MJPEG streaming, Snapshots, Crosshairs, UDP Red LED Controls
"""

import sys
import os
import time
import socket
import threading
from http.server import HTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
import cv2
import numpy as np

sys.path.append(r'C:\Program Files (x86)\MVS\Development\Samples\Python\MvImport')
try:
    from MvCameraControl_class import *
except Exception as e:
    print(f"Error importing MvCameraControl: {e}")

PORT = 8082
HEAD_IP = "192.168.2.116"
HEAD_PORT = 2000
GANTRY_IP = "192.168.1.116"
GANTRY_PORT = 1000

# Shared state
camera_state = {
    "top": {"online": False, "frame": None, "fps": 0, "model": "MV-CB060-10GM-S-W", "light": False},
    "bottom": {"online": False, "frame": None, "fps": 0, "model": "MV-CU013-A0UM", "light": False}
}

lock = threading.Lock()

def send_udp(ip, port, cmd):
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.sendto(cmd.encode('ascii'), (ip, port))
        sock.close()
        return True
    except Exception as ex:
        print(f"UDP Error {ip}:{port} {cmd} - {ex}")
        return False

def set_camera_light(target, state_on):
    # Upper Camera: 1025q (ON) / 1025k (OFF) to Head port 2000
    # Lower Camera: 10190q (ON) / 10190k (OFF) to Gantry port 1000
    if target in ("upper", "top", "both"):
        cmd = "1025q" if state_on else "1025k"
        send_udp(HEAD_IP, HEAD_PORT, cmd)
        camera_state["top"]["light"] = state_on
    if target in ("lower", "bottom", "both"):
        cmd = "10190q" if state_on else "10190k"
        send_udp(GANTRY_IP, GANTRY_PORT, cmd)
        camera_state["bottom"]["light"] = state_on

class CameraWorker(threading.Thread):
    def __init__(self, dev_type, cam_key, index):
        super().__init__(daemon=True)
        self.dev_type = dev_type
        self.cam_key = cam_key
        self.index = index
        self.running = True

    def run(self):
        while self.running:
            try:
                self.capture_loop()
            except Exception as e:
                print(f"[{self.cam_key}] Exception: {e}")
                camera_state[self.cam_key]["online"] = False
                time.sleep(2)

    def capture_loop(self):
        cam = MvCamera()
        dev_list = MV_CC_DEVICE_INFO_LIST()
        ret = MvCamera.MV_CC_EnumDevices(MV_GIGE_DEVICE | MV_USB_DEVICE, dev_list)
        if ret != 0 or dev_list.nDeviceNum <= self.index:
            camera_state[self.cam_key]["online"] = False
            time.sleep(1)
            return

        stDevInfo = cast(dev_list.pDeviceInfo[self.index], POINTER(MV_CC_DEVICE_INFO)).contents
        ret = cam.MV_CC_CreateHandle(stDevInfo)
        if ret != 0:
            time.sleep(1)
            return

        ret = cam.MV_CC_OpenDevice(MV_ACCESS_Exclusive, 0)
        if ret != 0:
            cam.MV_CC_DestroyHandle()
            time.sleep(1)
            return

        ret = cam.MV_CC_StartGrabbing()
        if ret != 0:
            cam.MV_CC_CloseDevice()
            cam.MV_CC_DestroyHandle()
            time.sleep(1)
            return

        camera_state[self.cam_key]["online"] = True
        print(f"[{self.cam_key.upper()} CAMERA] Online & Grabbing frames...")

        # Buffer for raw frames (up to 3072x2048)
        data_buf = (c_ubyte * (3072 * 2048 * 2))()
        frame_info = MV_FRAME_OUT_INFO_EX()

        fps_count = 0
        last_time = time.time()

        while self.running:
            ret = cam.MV_CC_GetOneFrameTimeout(data_buf, len(data_buf), frame_info, 1000)
            if ret == 0:
                w = frame_info.nWidth
                h = frame_info.nHeight
                
                # Convert buffer to numpy array
                img_data = np.frombuffer(data_buf, dtype=np.uint8, count=w * h)
                img = img_data.reshape((h, w))

                # Resize preview for smooth web streaming
                if self.cam_key == "top":
                    preview = cv2.resize(img, (960, 640), interpolation=cv2.INTER_LINEAR)
                else:
                    preview = cv2.resize(img, (640, 512), interpolation=cv2.INTER_LINEAR)

                # Draw subtle precision crosshairs and status
                color_img = cv2.cvtColor(preview, cv2.COLOR_GRAY2BGR)
                ch, cw = color_img.shape[:2]
                cx, cy = cw // 2, ch // 2
                
                # Crosshair lines
                cv2.line(color_img, (cx, 0), (cx, ch), (0, 255, 120), 1)
                cv2.line(color_img, (0, cy), (cw, cy), (0, 255, 120), 1)
                cv2.circle(color_img, (cx, cy), 20, (0, 255, 120), 1)
                cv2.circle(color_img, (cx, cy), 40, (0, 200, 255), 1)
                cv2.circle(color_img, (cx, cy), 2, (0, 0, 255), -1)

                # Encode to JPEG
                _, jpeg = cv2.imencode('.jpg', color_img, [int(cv2.IMWRITE_JPEG_QUALITY), 80])
                
                with lock:
                    camera_state[self.cam_key]["frame"] = jpeg.tobytes()
                    camera_state[self.cam_key]["online"] = True
                
                fps_count += 1
                now = time.time()
                if now - last_time >= 1.0:
                    camera_state[self.cam_key]["fps"] = fps_count
                    fps_count = 0
                    last_time = now
            else:
                time.sleep(0.01)

        cam.MV_CC_StopGrabbing()
        cam.MV_CC_CloseDevice()
        cam.MV_CC_DestroyHandle()

class StreamHandler(BaseHTTPRequestHandler):
    def end_headers(self):
        self.send_header('Access-Control-Allow-Origin', '*')
        super().end_headers()

    def do_OPTIONS(self):
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        url = urlparse(self.path)
        path = url.path
        qs = parse_qs(url.query)

        # 1. API: Camera LED Controls
        if path == "/api/camera/light":
            target = qs.get("cam", ["both"])[0].lower()
            state = int(qs.get("state", [1])[0]) == 1
            set_camera_light(target, state)
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            import json
            self.wfile.write(json.dumps({"success": True, "target": target, "state": state}).encode('utf-8'))
            return

        # 2. API: Status
        if path == "/status":
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            import json
            st = {
                "top": {"online": camera_state["top"]["online"], "fps": camera_state["top"]["fps"], "light": camera_state["top"]["light"], "model": camera_state["top"]["model"]},
                "bottom": {"online": camera_state["bottom"]["online"], "fps": camera_state["bottom"]["fps"], "light": camera_state["bottom"]["light"], "model": camera_state["bottom"]["model"]}
            }
            self.wfile.write(json.dumps(st).encode('utf-8'))
            return

        # 3. Snapshot (Single JPEG)
        if path in ("/snapshot/top", "/snapshot/bottom"):
            cam_key = "top" if "top" in path else "bottom"
            with lock:
                frame = camera_state[cam_key]["frame"]
            if frame:
                self.send_response(200)
                self.send_header('Content-Type', 'image/jpeg')
                self.send_header('Content-Length', str(len(frame)))
                self.end_headers()
                self.wfile.write(frame)
            else:
                self.send_response(503)
                self.end_headers()
            return

        # 4. MJPEG Live Video Streams
        if path in ("/stream/top", "/stream/bottom"):
            cam_key = "top" if "top" in path else "bottom"
            self.send_response(200)
            self.send_header('Content-Type', 'multipart/x-mixed-replace; boundary=frame')
            self.end_headers()

            while True:
                try:
                    with lock:
                        frame = camera_state[cam_key]["frame"]
                        online = camera_state[cam_key]["online"]

                    if frame is None or not online:
                        # Fallback test pattern image
                        blank = np.zeros((480, 640, 3), dtype=np.uint8)
                        cv2.putText(blank, f"Connecting {cam_key.upper()} Camera...", (140, 240), cv2.FONT_HERSHEY_SIMPLEX, 0.8, (0, 200, 255), 2)
                        _, jpeg = cv2.imencode('.jpg', blank)
                        frame = jpeg.tobytes()

                    self.wfile.write(b'--frame\r\n')
                    self.send_header('Content-Type', 'image/jpeg')
                    self.send_header('Content-Length', str(len(frame)))
                    self.end_headers()
                    self.wfile.write(frame)
                    self.wfile.write(b'\r\n')
                    time.sleep(0.04) # ~25 fps
                except (BrokenPipeError, ConnectionResetError):
                    break
            return

        self.send_response(404)
        self.end_headers()

def main():
    print(f"Starting SMT Dual-Camera Service on port {PORT}...")
    
    # Start top camera worker (Camera 0)
    worker_top = CameraWorker(MV_GIGE_DEVICE, "top", 0)
    worker_top.start()

    # Start bottom camera worker (Camera 1)
    worker_bottom = CameraWorker(MV_USB_DEVICE, "bottom", 1)
    worker_bottom.start()

    server = HTTPServer(('0.0.0.0', PORT), StreamHandler)
    print(f"Camera Streams Live at:\n  Top Camera:    http://localhost:{PORT}/stream/top\n  Bottom Camera: http://localhost:{PORT}/stream/bottom")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass

if __name__ == '__main__':
    main()
