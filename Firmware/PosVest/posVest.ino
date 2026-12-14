#include <Wire.h>
#include <BluetoothSerial.h>
#include <math.h>

#if !defined(CONFIG_BT_ENABLED) || !defined(CONFIG_BLUEDROID_ENABLED)
#error "Bluetooth is not enabled in this ESP32 build configuration."
#endif

BluetoothSerial SerialBT;

// ---------------- Pins / device ----------------
const char* BT_DEVICE_NAME = "ESP32_Posture_IoT";
const uint8_t MPU_ADDR = 0x68;
const int CALIBRATE_PIN = 0;   // BOOT button (active LOW)
const int buzzerPin = 25;

// ---------------- MOUNTING ----------------
#define AXIS_X 0
#define AXIS_Y 1
#define AXIS_Z 2
#define VERTICAL_AXIS AXIS_X
#define FORWARD_AXIS  AXIS_Y
#define VERTICAL_SIGN 1.0f
#define FORWARD_SIGN  -1.0f
#define DEBUG_AXES 0           // prints AX/AY/AZ over USB Serial
#define DEBUG_MOTION 1         // prints sit/stand decisions over USB Serial (use this to tune)

float axisValue(int axis, float ax, float ay, float az) {
  if (axis == AXIS_X) return ax;
  if (axis == AXIS_Y) return ay;
  return az;
}

// ---------------- Sampling / filters ----------------
// Sensor is processed at a fixed rate, so filters behave the same no matter
// how fast loop() runs (Bluetooth used to change the loop speed = random filtering).
const unsigned long SAMPLE_MS = 10;      // 100 Hz
const float MOTION_TAU_S = 0.15f;        // gyro-speed smoothing time constant

// ---------------- Slouch settings ----------------
const float SLOUCH_THRESHOLD_DEG = 15.0f;
const float LEAN_BACK_THRESHOLD_DEG = -12.0f;   // only used while STANDING
const unsigned long SLOUCH_HOLD_MS = 3000;
const unsigned long SEND_INTERVAL_MS = 200;

// ---------------- Sit/Stand detection ----------------
// A sit/stand = a real body MOVEMENT (gyro), then STILLNESS, with a big pitch
// difference between before and after. Slow slouching has almost no gyro
// movement, so it can no longer trigger a mode change.
const float MOTION_START_DPS   = 35.0f;   // TUNE: gyro speed that starts a movement
const float MOTION_STILL_DPS   = 18.0f;   // TUNE: below this you are "still"
const unsigned long MIN_MOVE_MS = 350;    // shorter = bump/tap, ignored
const unsigned long MAX_MOVE_MS = 8000;   // after this, settle anyway if calm-ish
const unsigned long SETTLE_MS   = 1500;   // must stay still this long after moving
const float TRANSITION_DEG      = 25.0f;  // TUNE: min pitch change for a sit/stand
const unsigned long LOCKOUT_MS  = 2000;   // ignore movements right after a switch

// Sign of the pitch change when you SIT DOWN (read "delta=" in the log).
//  0  = unknown: decide by nearest learned baseline (toggle on first use)
// +1  = sitting makes pitch go up, -1 = sitting makes pitch go down
// Setting this stops wrong-direction events from flipping the mode.
const float SIT_DIRECTION = 0.0f;

// ---------------- Buzzer pattern ----------------
const unsigned long BEEP_PERIOD_MS = 1000;
const unsigned long BEEP_ON_MS = 200;

// ---------------- State ----------------
bool isSitting = false;
bool buzzerEnabled = false;

float standBaseline = 0.0f;
float sitBaseline = 0.0f;
bool sitBaselineLearned = false;

float filteredPitch = 0.0f;
bool hasFiltered = false;

float gyroBiasX = 0, gyroBiasY = 0, gyroBiasZ = 0;
float motionDps = 0.0f;

enum MoveState { MS_IDLE, MS_MOVING, MS_SETTLING };
MoveState moveState = MS_IDLE;
float stillPitch = 0.0f;           // last pitch while still (pre-movement reference)
float pitchBeforeMove = 0.0f;
unsigned long moveStartMs = 0;
unsigned long settleStartMs = 0;
unsigned long lastSwitchMs = 0;

bool isSlouching = false;
unsigned long badPostureStart = 0;
unsigned long totalSlouchMs = 0;
unsigned int slouchCount = 0;

unsigned long lastSampleMs = 0;
unsigned long lastSendMs = 0;
unsigned long lastBtnMs = 0;

// ---------------- MPU6050 ----------------
void writeMPU(uint8_t reg, uint8_t val) {
  Wire.beginTransmission(MPU_ADDR);
  Wire.write(reg);
  Wire.write(val);
  Wire.endTransmission(true);
}

bool readIMU(float &ax, float &ay, float &az, float &gx, float &gy, float &gz) {
  Wire.beginTransmission(MPU_ADDR);
  Wire.write(0x3B);  // ACCEL_XOUT_H ... GYRO_ZOUT_L (14 bytes)
  if (Wire.endTransmission(false) != 0) return false;
  if (Wire.requestFrom(MPU_ADDR, (uint8_t)14, (uint8_t)true) < 14) return false;

  int16_t r[7];
  for (int i = 0; i < 7; i++) {
    uint8_t hi = Wire.read();
    uint8_t lo = Wire.read();
    r[i] = (int16_t)((hi << 8) | lo);
  }
  ax = r[0] / 16384.0f;  ay = r[1] / 16384.0f;  az = r[2] / 16384.0f;
  // r[3] = temperature (unused)
  gx = r[4] / 131.0f;    gy = r[5] / 131.0f;    gz = r[6] / 131.0f;   // deg/s
  return true;
}

// Average the gyro while still; removes the few deg/s offset every MPU6050 has.
void estimateGyroBias() {
  float sx = 0, sy = 0, sz = 0;
  int n = 0;
  for (int i = 0; i < 150; i++) {
    float ax, ay, az, gx, gy, gz;
    if (readIMU(ax, ay, az, gx, gy, gz)) { sx += gx; sy += gy; sz += gz; n++; }
    delay(3);
  }
  if (n > 50) { gyroBiasX = sx / n; gyroBiasY = sy / n; gyroBiasZ = sz / n; }
}

// ---------------- Helpers ----------------
void sendBoth(const String &msg) {
  Serial.print(msg);
  if (SerialBT.hasClient()) SerialBT.print(msg);
}

void dbg(const String &msg) {
#if DEBUG_MOTION
  Serial.println(msg);
#endif
}

float activeBaseline() {
  return isSitting ? sitBaseline : standBaseline;
}

void resetSlouchTracking() {
  isSlouching = false;
  badPostureStart = 0;
}

void resetMotionDetector() {
  moveState = MS_IDLE;
  stillPitch = filteredPitch;
}

void setMode(bool sitting, bool learnBaseline) {
  isSitting = sitting;
  if (sitting && (learnBaseline || !sitBaselineLearned)) {
    sitBaseline = filteredPitch;
    sitBaselineLearned = true;
  }
  resetSlouchTracking();
  resetMotionDetector();
  lastSwitchMs = millis();
  sendBoth(isSitting ? "MODE=SIT\n" : "MODE=STAND\n");
}

void calibratePosture() {
  estimateGyroBias();
  standBaseline = filteredPitch;
  isSitting = false;
  sitBaselineLearned = false;
  slouchCount = 0;
  totalSlouchMs = 0;
  resetSlouchTracking();
  resetMotionDetector();
  lastSwitchMs = millis();
  sendBoth("CALIBRATED,BASELINE=" + String(standBaseline, 2) + "\n");
}

void updateBuzzer(bool active, unsigned long now) {
  if (!active) {
    digitalWrite(buzzerPin, HIGH);
    return;
  }
  digitalWrite(buzzerPin, (now % BEEP_PERIOD_MS) < BEEP_ON_MS ? HIGH : LOW);
}

void handleCommand(String cmd) {
  cmd.trim();
  if (cmd.length() == 0) return;

  if (cmd.equalsIgnoreCase("CAL")) {
    calibratePosture();
  } else if (cmd.equalsIgnoreCase("RESET")) {
    slouchCount = 0;
    totalSlouchMs = 0;
    resetSlouchTracking();
    sendBoth("STATS_RESET\n");
  } else if (cmd.equalsIgnoreCase("SET_SIT")) {
    setMode(true, false);
  } else if (cmd.equalsIgnoreCase("SET_STAND")) {
    setMode(false, false);
  } else if (cmd.equalsIgnoreCase("BUZZ_ON")) {
    buzzerEnabled = true;
    sendBoth("BUZZ=ON\n");
  } else if (cmd.equalsIgnoreCase("BUZZ_OFF")) {
    buzzerEnabled = false;
    digitalWrite(buzzerPin, LOW);
    sendBoth("BUZZ=OFF\n");
  } else {
    sendBoth("ERR,UNKNOWN_CMD\n");
  }
}

// Decide what the settled posture is after a real movement.
void evaluateTransition() {
  float delta = filteredPitch - pitchBeforeMove;
  dbg("SETTLED delta=" + String(delta, 1) + " pitch=" + String(filteredPitch, 1) +
      " mode=" + (isSitting ? "SIT" : "STAND"));

  if (fabs(delta) < TRANSITION_DEG) {
    dbg("  -> ignored (pitch change too small)");
    return;
  }

  bool wantSit;
  if (SIT_DIRECTION != 0.0f) {
    wantSit = (delta * SIT_DIRECTION) > 0;            // direction tells us which way
  } else if (sitBaselineLearned) {
    wantSit = fabs(filteredPitch - sitBaseline) < fabs(filteredPitch - standBaseline);
  } else {
    wantSit = !isSitting;                             // first time: toggle
  }

  if (wantSit == isSitting) {
    dbg("  -> ignored (already in that mode)");
    return;
  }
  dbg(wantSit ? "  -> SWITCH TO SIT" : "  -> SWITCH TO STAND");
  setMode(wantSit, true);
}

void updateMotionDetector(unsigned long now) {
  switch (moveState) {
    case MS_IDLE:
      if (motionDps < MOTION_STILL_DPS) stillPitch = filteredPitch;
      if (motionDps > MOTION_START_DPS && (now - lastSwitchMs) > LOCKOUT_MS) {
        moveState = MS_MOVING;
        moveStartMs = now;
        pitchBeforeMove = stillPitch;
        dbg("MOVE start, pitchBefore=" + String(pitchBeforeMove, 1));
      }
      break;

    case MS_MOVING:
      if (now - moveStartMs > MAX_MOVE_MS) {
        if (motionDps < MOTION_START_DPS) {
          // Long but calm now (e.g. shifting in the chair after sitting): still evaluate it
          dbg("MOVE long, now calm (motion=" + String(motionDps, 1) + ") -> settling");
          moveState = MS_SETTLING;
          settleStartMs = now;
        } else {
          dbg("MOVE too long, still moving (motion=" + String(motionDps, 1) + ") -> ignored");
          moveState = MS_IDLE;
        }
      } else if (motionDps < MOTION_STILL_DPS) {
        if (now - moveStartMs < MIN_MOVE_MS) {
          dbg("MOVE too short (bump) -> ignored");
          moveState = MS_IDLE;
        } else {
          moveState = MS_SETTLING;
          settleStartMs = now;
        }
      }
      break;

    case MS_SETTLING:
      if (motionDps > MOTION_START_DPS) {
        moveState = MS_MOVING;                 // a real new movement, keep waiting
        moveStartMs = now;
      } else if (now - settleStartMs >= SETTLE_MS) {
        evaluateTransition();
        moveState = MS_IDLE;
        stillPitch = filteredPitch;
      }
      break;
  }
}

// ---------------- Arduino ----------------
void setup() {
  Serial.begin(115200);
  pinMode(CALIBRATE_PIN, INPUT_PULLUP);
  pinMode(buzzerPin, OUTPUT);
  digitalWrite(buzzerPin, HIGH);

  Wire.begin(17, 16);
  Wire.setClock(400000);

  writeMPU(0x6B, 0x00);  // wake MPU6050
  writeMPU(0x1A, 0x03);  // digital low-pass filter ~44 Hz (less noise)
  writeMPU(0x1B, 0x00);  // gyro +/-250 dps
  writeMPU(0x1C, 0x00);  // accel +/-2 g
  delay(100);

  Serial.println("Keep still: measuring gyro offset...");
  estimateGyroBias();

  SerialBT.begin(BT_DEVICE_NAME, false);
  SerialBT.enableSSP();

  Serial.println("MPU6050 + Bluetooth initialized. Starting in STANDING mode.");
  lastSampleMs = millis();
}

void loop() {
  unsigned long now = millis();

  // BOOT button calibration (debounced)
  static bool lastBtnState = HIGH;
  bool btnState = digitalRead(CALIBRATE_PIN);
  if (lastBtnState == HIGH && btnState == LOW && (now - lastBtnMs) > 300) {
    lastBtnMs = now;
    calibratePosture();
  }
  lastBtnState = btnState;

  // Bluetooth commands
  while (SerialBT.available()) {
    String cmd = SerialBT.readStringUntil('\n');
    handleCommand(cmd);
  }

  // Fixed-rate sensor processing
  if (now - lastSampleMs < SAMPLE_MS) return;
  unsigned long elapsedMs = now - lastSampleMs;
  lastSampleMs = now;
  float dt = elapsedMs / 1000.0f;

  float ax, ay, az, gx, gy, gz;
  if (!readIMU(ax, ay, az, gx, gy, gz)) {
    updateBuzzer(false, now);
    if (now - lastSendMs >= SEND_INTERVAL_MS) {
      lastSendMs = now;
      sendBoth("ERR,MPU_READ_FAILED\n");
    }
    return;
  }

  float vert = VERTICAL_SIGN * axisValue(VERTICAL_AXIS, ax, ay, az);
  float fwd  = FORWARD_SIGN  * axisValue(FORWARD_AXIS, ax, ay, az);
  float pitchDeg = atan2(fwd, vert) * 180.0f / PI;

  // Only the Z gyro: Z points sideways, so it measures forward/back rotation
  // (sitting down / standing up). Twisting and side movement are ignored.
  float gzc = gz - gyroBiasZ;
  float gyroMag = fabs(gzc);

#if DEBUG_AXES
  static unsigned long lastDbgMs = 0;
  if (now - lastDbgMs >= 200) {
    lastDbgMs = now;
    Serial.printf("AX=%.2f AY=%.2f AZ=%.2f GZ=%.1f dps\n", ax, ay, az, gzc);
  }
#endif

  float aMotion = dt / (MOTION_TAU_S + dt);
  if (!hasFiltered) {
    filteredPitch = pitchDeg;
    standBaseline = pitchDeg;
    sitBaseline = pitchDeg;
    stillPitch = pitchDeg;
    motionDps = 0;
    hasFiltered = true;
    lastSwitchMs = now;
  } else {
    filteredPitch = 0.2f * pitchDeg + 0.8f * filteredPitch;   // same smoothing as your original
    motionDps     += aMotion * (gyroMag - motionDps);
  }

  // Sit/Stand auto-detection
  updateMotionDetector(now);

#if DEBUG_MOTION
  static unsigned long lastMotDbgMs = 0;
  if (now - lastMotDbgMs >= 1000) {
    lastMotDbgMs = now;
    Serial.println("motion=" + String(motionDps, 1) + " dps  pitch=" + String(filteredPitch, 1) +
                   "  state=" + String(moveState == MS_IDLE ? "IDLE" : moveState == MS_MOVING ? "MOVING" : "SETTLING"));
  }
#endif

  // Slouch detection (relative to the active mode's baseline)
  float relPitch = filteredPitch - activeBaseline();
  bool badAngleNow = (relPitch >= SLOUCH_THRESHOLD_DEG);

  if (badAngleNow) {
    if (badPostureStart == 0) {
      badPostureStart = now;
    } else if (!isSlouching && (now - badPostureStart >= SLOUCH_HOLD_MS)) {
      isSlouching = true;
      slouchCount++;
    }
  } else {
    badPostureStart = 0;
    isSlouching = false;
  }

  if (isSlouching) totalSlouchMs += elapsedMs;

  // Status label
  String statusLabel = isSitting ? "SITTING" : "STANDING";
  if (isSlouching) {
    statusLabel = "LEANING";
  } else if (relPitch <= LEAN_BACK_THRESHOLD_DEG) {
    statusLabel = "SLOUCH";
  }

  updateBuzzer(isSlouching && buzzerEnabled, now);

  // Telemetry: rel_pitch,abs_pitch,status,slouch_count,slouch_sec
  if (now - lastSendMs >= SEND_INTERVAL_MS) {
    lastSendMs = now;
    String payload = String(relPitch, 2) + "," +
                     String(filteredPitch, 2) + "," +
                     statusLabel + "," +
                     String(slouchCount) + "," +
                     String(totalSlouchMs / 1000.0f, 1) + "\n";
    sendBoth(payload);
  }
}