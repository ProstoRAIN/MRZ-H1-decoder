import javax.swing.JOptionPane;
import javax.sound.sampled.*;
import java.util.*;
import java.io.*;
import java.text.SimpleDateFormat;
import java.util.concurrent.LinkedBlockingQueue;


final float SAMPLE_RATE = 48000.0f;
final int BUFFER_SIZE = 8192;

TargetDataLine audioLine;
volatile boolean isRunning = true;
volatile boolean audioRunning = false;
volatile boolean invertSignal = false;
boolean usePcTimeForRate = false;
float fastDc = 0.0f;
volatile float signalGain = 1.0f;
volatile boolean useDigitalFilter = true;
volatile boolean useAGC = false;
DCBlocker dcBlocker = new DCBlocker(SAMPLE_RATE, 10.0f);
Biquad audioHP = new Biquad();
Biquad audioLP = new Biquad();
AudioAGC audioAGC = new AudioAGC(SAMPLE_RATE);
volatile long clippedSamples = 0;
volatile boolean dspResetRequested = false;


// Очередь для асинхронной записи на диск
LinkedBlockingQueue<String> csvQueue = new LinkedBlockingQueue<String>();
volatile boolean kmlNeedsUpdate = false;

// Список аудиоустройств
ArrayList<Mixer.Info> inputMixers = new ArrayList<Mixer.Info>();
int selectedMixerIdx = 0;
boolean dropdownOpen = false;

// Точка наблюдателя (по умолчанию Кстово)
double obsLat = 56.15100;
double obsLon = 44.19700;
double obsAlt = 120.0;
String obsInputStr = "56.15100, 44.19700";
boolean editingObs = false;

// Расчетные параметры наведения антенны
double targetAzimuth = 0.0;
double targetDistKm = 0.0;
double targetElevation = 0.0;

// Буфер осциллографа
float[] scopeBuffer = new float[360];
int scopeIdx = 0;

// История для графиков (до 1500 точек)
FloatList histAlt = new FloatList();
FloatList histTemp = new FloatList();
FloatList histTempRate = new FloatList();
FloatList histRH = new FloatList();
final int MAX_HISTORY = 1500;

// Буфер для скользящего расчета скорости изменения температуры (окно 15 сек)
FloatList rateWinTemp = new FloatList();
ArrayList<Double> rateWinTimeSec = new ArrayList<Double>();
float currentTempRate = 0.0f;

// Запись в CSV и KML
boolean recordEnabled = true;
String sessionBaseName = "";
ArrayList<String> kmlCoords = new ArrayList<String>();

MRZDemodulator demodulator;
MRZDecoder decoder;

ArrayList<String> debugLog = new ArrayList<String>();
final int MAX_LOG_LINES = 5;

RectButton btnAudioDrop, btnInvert, btnTimeSrc, btnRecord, btnMap, btnGainDown, btnGainUp, btnClear, btnAbout;

void setup() {
  size(1480, 820);
  surface.setTitle("МРЗ-Н1 — Станция приема телеметрии метеозондов v.2.6");
  textFont(createFont("Consolas", 13));

  decoder = new MRZDecoder();
  demodulator = new MRZDemodulator(SAMPLE_RATE, 2399.0f, decoder);
  configureDSP();

  loadObserverCoords();
  loadSondeHubConfig();

  // Кнопки верхней панели
  btnAudioDrop    = new RectButton(20, 15, 290, 32, "Вход: Поиск устройств...");
  btnInvert       = new RectButton(318, 15, 130, 32, "Инверсия: ВЫКЛ");
  btnGainDown     = new RectButton(456, 15, 65, 32, "Усил.-");
  btnGainUp       = new RectButton(528, 15, 65, 32, "Усил.+");
  btnTimeSrc      = new RectButton(601, 15, 135, 32, "Время dT: Зонд");
  btnMap          = new RectButton(1100, 15, 165, 32, "Копировать коорд.");
  btnRecord       = new RectButton(1273, 15, 110, 32, "Запись: ВКЛ");
  btnClear        = new RectButton(1390, 15, 70, 32, "Сброс");
  btnAbout = new RectButton(1365, 672, 80, 28, "About");

  // Кнопки панели управления SondeHub (справа от журнала)
  btnSondeHub     = new RectButton(780, 672, 200, 32, "Отправка: ВЫКЛ");
  btnShStationMap = new RectButton(992, 672, 230, 32, "Станция на карте: ДА");

  initSessionFiles();
  startDiskWriterThread();
  startSondeHubThread();
  scanAudioDevices();
  openAudioDevice(selectedMixerIdx);
}

void startDiskWriterThread() {
  Thread diskThread = new Thread(new Runnable() {
    public void run() {
      while (isRunning) {
        try {
          String csvLine = csvQueue.poll();
          if (csvLine != null) {
            PrintWriter pw = new PrintWriter(new FileWriter(sessionBaseName + ".csv", true));
            pw.println(csvLine);
            pw.close();
          }
          if (kmlNeedsUpdate) {
            kmlNeedsUpdate = false;
            String idStr = String.format(Locale.US, "%06d-%06d", decoder.snC, decoder.snD);
            writeKMLFile(idStr);
          }
          Thread.sleep(20);
        } catch (Exception e) {}
      }
    }
  });
  diskThread.setDaemon(true);
  diskThread.start();
}

void loadObserverCoords() {
  File f = new File(sketchPath("observer.txt"));
  if (f.exists()) {
    String[] lines = loadStrings(f);
    if (lines != null && lines.length > 0) {
      obsInputStr = lines[0].trim();
      parseObserverInput(obsInputStr);
    }
  }
}

void saveObserverCoords() {
  saveStrings(sketchPath("observer.txt"), new String[] { obsInputStr });
}

void parseObserverInput(String s) {
  try {
    String clean = s.replace(";", ",").replace(" ", ",");
    String[] parts = clean.split(",");
    ArrayList<Double> nums = new ArrayList<Double>();
    for (String p : parts) {
      if (p.trim().length() > 0) {
        nums.add(Double.parseDouble(p.trim()));
      }
    }
    if (nums.size() >= 2) {
      obsLat = nums.get(0);
      obsLon = nums.get(1);
      obsInputStr = String.format(Locale.US, "%.5f, %.5f", obsLat, obsLon);
      saveObserverCoords();
      updateAntennaBearing();
      addLog("[INFO] Точка наблюдателя обновлена: " + obsInputStr);
    }
  } catch (Exception e) {
    addLog("[ОШИБКА] Неверный формат координат. Введите: 56.15100, 44.19700");
  }
}

void updateAntennaBearing() {
  if (Math.abs(decoder.lat) < 0.01 && Math.abs(decoder.lon) < 0.01) return;

  double lat1 = Math.toRadians(obsLat);
  double lon1 = Math.toRadians(obsLon);
  double lat2 = Math.toRadians(decoder.lat);
  double lon2 = Math.toRadians(decoder.lon);

  double dLat = lat2 - lat1;
  double dLon = lon2 - lon1;

  double a = Math.sin(dLat / 2) * Math.sin(dLat / 2) +
             Math.cos(lat1) * Math.cos(lat2) * Math.sin(dLon / 2) * Math.sin(dLon / 2);
  double c = 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
  double R = 6371.0;
  targetDistKm = R * c;

  double y = Math.sin(dLon) * Math.cos(lat2);
  double x = Math.cos(lat1) * Math.sin(lat2) - Math.sin(lat1) * Math.cos(lat2) * Math.cos(dLon);
  double brng = Math.toDegrees(Math.atan2(y, x));
  targetAzimuth = (brng + 360.0) % 360.0;

  double distM = targetDistKm * 1000.0;
  double dH = decoder.alt - obsAlt;
  if (distM > 10.0) {
    double earthDrop = (distM * distM) / (2.0 * 6371000.0);
    targetElevation = Math.toDegrees(Math.atan2(dH - earthDrop, distM));
  } else {
    targetElevation = 90.0;
  }
}

void initSessionFiles() {
  File dir = new File(sketchPath("logs"));
  if (!dir.exists()) dir.mkdirs();
  String stamp = new SimpleDateFormat("yyyy-MM-dd_HH-mm-ss").format(new Date());
  sessionBaseName = sketchPath("logs/MRZ_" + stamp);

  csvQueue.offer("PC_Time;UTC_Date;UTC_Time;Subframe;Sonde_ID;FW;Batt_V;Lat;Lon;Alt_m;Speed_ms;Heading_deg;VertVel_ms;Temp_C;TempRate_Cmin;Humidity_pct;Sats;Azimuth_deg;Dist_km");
}

void saveTelemetryPoint() {
  updateAntennaBearing();
  enqueueSondeHubPacket();

  if (!recordEnabled) return;

  String pcTimeStr = new SimpleDateFormat("HH:mm:ss").format(new Date());
  String dateStr = (decoder.yr > 0) ? String.format("%04d-%02d-%02d", decoder.yr, decoder.mth, decoder.day) : "0000-00-00";
  String timeStr = String.format("%02d:%02d:%02d", decoder.hrs, decoder.min, decoder.sec);
  String idStr = String.format(Locale.US, "%06d-%06d", decoder.snC, decoder.snD);

  csvQueue.offer(String.format(Locale.US, "%s;%s;%s;%d;%s;%d;%.2f;%.6f;%.6f;%.2f;%.2f;%.1f;%.2f;%.2f;%.2f;%.1f;%d;%.1f;%.2f",
    pcTimeStr, dateStr, timeStr, decoder.subcnt2, idStr, decoder.verFW, decoder.batt,
    decoder.lat, decoder.lon, decoder.alt, decoder.vH, decoder.vD, decoder.vV,
    decoder.T, currentTempRate, decoder.RH, decoder.numSats, targetAzimuth, targetDistKm));

  if (Math.abs(decoder.lat) > 0.1 && Math.abs(decoder.lon) > 0.1) {
    synchronized (kmlCoords) {
      kmlCoords.add(String.format(Locale.US, "%.6f,%.6f,%.1f", decoder.lon, decoder.lat, decoder.alt));
    }
    kmlNeedsUpdate = true;
  }
}

void writeKMLFile(String sondeId) {
  String L = "" + (char)60;
  String R = "" + (char)62;
  String Q = "" + (char)34;
  String kmlNs = "http://" + "www.opengis.net/kml/2.2";
  try {
    PrintWriter kml = new PrintWriter(new FileWriter(sessionBaseName + ".kml", false));
    kml.println(L + "?xml version=" + Q + "1.0" + Q + " encoding=" + Q + "UTF-8" + Q + "?" + R);
    kml.println(L + "kml xmlns=" + Q + kmlNs + Q + R);
    kml.println(L + "Document" + R);
    kml.println("  " + L + "name" + R + "MRZ-N1 (" + sondeId + ")" + L + "/name" + R);
    kml.println("  " + L + "Style id=" + Q + "trackStyle" + Q + R + L + "LineStyle" + R + L + "color" + R + "ff00e682" + L + "/color" + R + L + "width" + R + "3" + L + "/width" + R + L + "/LineStyle" + R + L + "/Style" + R);
    kml.println("  " + L + "Placemark" + R);
    kml.println("    " + L + "name" + R + "Track" + L + "/name" + R);
    kml.println("    " + L + "styleUrl" + R + "#trackStyle" + L + "/styleUrl" + R);
    kml.println("    " + L + "LineString" + R);
    kml.println("      " + L + "extrude" + R + "1" + L + "/extrude" + R);
    kml.println("      " + L + "tessellate" + R + "1" + L + "/tessellate" + R);
    kml.println("      " + L + "altitudeMode" + R + "absolute" + L + "/altitudeMode" + R);
    kml.println("      " + L + "coordinates" + R);
    synchronized (kmlCoords) {
      for (String c : kmlCoords) kml.println("        " + c);
    }
    kml.println("      " + L + "/coordinates" + R);
    kml.println("    " + L + "/LineString" + R);
    kml.println("  " + L + "/Placemark" + R);
    kml.println(L + "/Document" + R);
    kml.println(L + "/kml" + R);
    kml.close();
  } catch (Exception e) {}
}

void copyCoordsToClipboard() {
  double targetLat = (Math.abs(decoder.lat) > 0.1) ? decoder.lat : obsLat;
  double targetLon = (Math.abs(decoder.lon) > 0.1) ? decoder.lon : obsLon;

  String coords = String.format(Locale.US, "%.6f, %.6f", targetLat, targetLon);
  java.awt.datatransfer.StringSelection sel = new java.awt.datatransfer.StringSelection(coords);
  java.awt.Toolkit.getDefaultToolkit().getSystemClipboard().setContents(sel, sel);

  addLog("[OK] Координаты скопированы в буфер: " + coords);
}

// ============================================================================
// ЗАХВАТ АУДИО И ОТРИСОВКА ИНТЕРФЕЙСА
// ============================================================================

void configureDSP() {
  // Широкая стартовая полоса. Точные срезы нужно подобрать по WAV-записи.
  audioHP.setHighPass(SAMPLE_RATE, 30.0f, 0.707f);
  audioLP.setLowPass(SAMPLE_RATE, 5000.0f, 0.707f);
}

void resetDSP() {
  dcBlocker.reset();
  audioHP.reset();
  audioLP.reset();
  audioAGC.reset();
  fastDc = 0.0f;
  clippedSamples = 0;
}

void scanAudioDevices() {
inputMixers.clear();
AudioFormat format = new AudioFormat(SAMPLE_RATE, 16, 1, true, false);
DataLine.Info targetInfo = new DataLine.Info(TargetDataLine.class, format);
Mixer.Info[] mixers = AudioSystem.getMixerInfo();
for (Mixer.Info info : mixers) {
Mixer m = AudioSystem.getMixer(info);
if (m.isLineSupported(targetInfo)) inputMixers.add(info);
}
if (inputMixers.size() > 0) {
btnAudioDrop.label = "Вход: " + trimText(inputMixers.get(0).getName(), 26);
} else {
btnAudioDrop.label = "Вход: Нет устройств 48кГц";
}
}
void openAudioDevice(int index) {
  audioRunning = false; // <-- БЫЛО isRunning = false;
  if (audioLine != null) {
    try { audioLine.stop(); audioLine.close(); } catch (Exception e) {}
  }
  if (index < 0 || index >= inputMixers.size()) return;
  try {
    Mixer.Info info = inputMixers.get(index);
    Mixer mixer = AudioSystem.getMixer(info);
    AudioFormat format = new AudioFormat(SAMPLE_RATE, 16, 1, true, false);
    DataLine.Info lineInfo = new DataLine.Info(TargetDataLine.class, format);
    audioLine = (TargetDataLine) mixer.getLine(lineInfo);
    audioLine.open(format, BUFFER_SIZE * 2);
    resetDSP();
    audioLine.start();
    audioRunning = true; // <-- БЫЛО isRunning = true;
    btnAudioDrop.label = "Вход: " + trimText(info.getName(), 26);
    addLog("[OK] Аудиовход: " + info.getName());
    Thread audioThread = new Thread(new Runnable() {
      public void run() {
        byte[] rawBytes = new byte[BUFFER_SIZE];
        while (audioRunning && isRunning) { // <-- БЫЛО while (isRunning)
int bytesRead = audioLine.read(rawBytes, 0, rawBytes.length);
for (int i = 0; i < bytesRead - 1; i += 2) {
int low = rawBytes[i] & 0xFF;
int high = rawBytes[i + 1];
short sample16 = (short) ((high << 8) | low);
if (dspResetRequested) {
  resetDSP();
  dspResetRequested = false;
}
float sample = sample16 / 32768.0f;
if (Math.abs(sample16) >= 32760) clippedSamples++;

// Удаление постоянной составляющей
float cleanSample = dcBlocker.process(sample);

// Цифровая полоса: ФВЧ 30 Гц + ФНЧ 5 кГц (параметры настраиваемые в коде)
if (useDigitalFilter) {
  cleanSample = audioHP.process(cleanSample);
  cleanSample = audioLP.process(cleanSample);
}

// Существующее ручное усиление
cleanSample *= signalGain;

// AGC по RMS. По умолчанию выключена; включается клавишей F2.
if (useAGC) cleanSample = audioAGC.process(cleanSample);

if (invertSignal) cleanSample = -cleanSample;
if (i % 12 == 0) {
  scopeBuffer[scopeIdx] = constrain(cleanSample * 1.3f, -1.0f, 1.0f);
  scopeIdx = (scopeIdx + 1) % scopeBuffer.length;
}
demodulator.processSample(cleanSample);
}
}
}
});
audioThread.setPriority(Thread.MAX_PRIORITY);
audioThread.setDaemon(true);
audioThread.start();
} catch (Exception e) {
addLog("[ОШИБКА АУДИО] " + e.getMessage());
}
}
void draw() {
background(20, 23, 28);
drawTopBar();
drawOscilloscope();
drawDashboard();
drawCharts();
drawBottomPanels();
if (dropdownOpen) drawAudioDropdown();
}
void drawTopBar() {
btnInvert.label = "Инверсия: " + (invertSignal ? "ВКЛ" : "ВЫКЛ");
btnInvert.active = invertSignal;
btnTimeSrc.label = "Время dT: " + (usePcTimeForRate ? "ПК" : "Зонд");
btnTimeSrc.active = usePcTimeForRate;
btnRecord.label = "Запись: " + (recordEnabled ? "ВКЛ" : "ВЫКЛ");
btnRecord.active = recordEnabled;
btnAudioDrop.display();
btnInvert.display();
btnGainDown.display();
btnGainUp.display();
btnTimeSrc.display();
btnMap.display();
btnRecord.display();
btnClear.display();
fill(175);
textAlign(LEFT, CENTER);
textSize(13);
text("OK: " + decoder.framesOk + " (испр: " + decoder.framesRecovered + ")  |  Ошибки CRC: " + decoder.framesBad, 750, 31);
}
void drawOscilloscope() {
fill(14, 16, 20);
stroke(55, 65, 80);
rect(20, 62, 360, 215, 6);
stroke(35, 45, 55);
line(20, 170, 380, 170);
line(20, 116, 380, 116);
line(20, 224, 380, 224);
noFill();
stroke(0, 230, 130);
beginShape();
for (int i = 0; i < scopeBuffer.length; i++) {
int idx = (scopeIdx + i) % scopeBuffer.length;
float y = 170 - scopeBuffer[idx] * 85;
vertex(20 + i, y);
}
endShape();
fill(190);
textAlign(LEFT, TOP);
textSize(12);
text("Усил: " + nf(signalGain, 1, 1) + "x | Фильтр F1: " + (useDigitalFilter ? "ВКЛ" : "ВЫКЛ") + " | AGC F2: " + (useAGC ? "ВКЛ" : "ВЫКЛ"), 30, 68);
fill(demodulator.headerLocked ? color(0, 230, 120) : color(220, 150, 50));
textAlign(RIGHT, TOP);
text(demodulator.headerLocked ? "● ПРИЕМ КАДРА" : "○ ПОИСК СИНХРО", 370, 68);
textSize(13);
}
String formatCalibDate(long raw) {
if (raw <= 0) return "---";
// Если формат ДДММГГ (например 150425 -> 15.04.2025)
if (raw >= 10100 && raw <= 311299) {
int yy = (int)(raw % 100) + 2000;
int mm = (int)((raw / 100) % 100);
int dd = (int)(raw / 10000);
if (mm >= 1 && mm <= 12 && dd >= 1 && dd <= 31) {
return String.format("%02d.%02d.%04d", dd, mm, yy);
}
}
return str((int)raw);
}
void drawDashboard() {
fill(28, 33, 41);
stroke(55, 65, 80);
rect(395, 62, 1065, 215, 6);
fill(110, 195, 255);
textAlign(LEFT, CENTER);
    String idStr = (decoder.snC > 0 || decoder.snD > 0) ? String.format(Locale.US, "%06d-%06d", decoder.snC, decoder.snD) : "---";
    String fwStr = (decoder.verFW > 0) ? ("FW:" + decoder.verFW) : "FW:--";
    String mcuStr = (decoder.tMcu > -100) ? ("t°МК:" + nf(decoder.tMcu, 1, 1) + "°C") : "t°МК:--";
    String calStr = formatCalibDate(decoder.mnfDate);
    String timeStr = String.format("%02d:%02d:%02d UTC", decoder.hrs, decoder.min, decoder.sec);
    text("МРЗ-Н1 | ID:" + idStr + " | " + fwStr + " | " + mcuStr + " | Калибр:" + calStr + " | " + timeStr + " | GPS:" + decoder.numSats, 412, 82);
// Поле редактирования координат наблюдателя
fill(160, 175, 195);
textAlign(RIGHT, CENTER);
text("Наблюдатель:", 1235, 82);
fill(editingObs ? color(35, 50, 70) : color(18, 22, 28));
stroke(editingObs ? color(100, 200, 255) : color(75, 90, 110));
rect(1242, 68, 202, 28, 4);
fill(255);
textAlign(LEFT, CENTER);
text(obsInputStr + (editingObs && (frameCount % 30 < 15) ? "|" : ""), 1250, 82);
stroke(48, 56, 68);
line(412, 102, 1444, 102);
// Ряд 1 (5 карточек: Координаты, Высота, Верт. скорость, Напряжение АКБ, Ветер)
drawGaugeCard(412, 112, 248, 72, "КООРДИНАТЫ ЗОНДА (клик-копия)",
nf((float)decoder.lat, 1, 5) + "°  " + nf((float)decoder.lon, 1, 5) + "°", color(240));
drawGaugeCard(668, 112, 148, 72, "ВЫСОТА (GPS)",
nf((float)decoder.alt, 1, 1) + " м", color(100, 240, 160));
drawGaugeCard(824, 112, 152, 72, "ВЕРТ. СКОРОСТЬ",
(decoder.vV >= 0 ? "+" : "") + nf((float)decoder.vV, 1, 1) + " м/с", color(180, 240, 200));
    // Температура воздуха
    color battCol = color(100, 240, 160);
    if (decoder.batt > 0 && decoder.batt < 2.7f) battCol = color(255, 110, 110);
    else if (decoder.batt > 0 && decoder.batt < 3.1f) battCol = color(255, 210, 90);
    drawGaugeCard(984, 112, 142, 72, "АКБ  |  ТЕМП. МК",
      (decoder.batt > 0 ? nf(decoder.batt, 1, 2) + "В" : "--В"), battCol);

drawGaugeCard(1134, 112, 310, 72, "ВЕТЕР: СКОРОСТЬ | НАПРАВЛ.",
nf((float)decoder.vH, 1, 1) + " м/с  |  " + nf((float)decoder.vD, 1, 0) + "°", color(240));
// Ряд 2 (4 карточки: Температура, Влажность, Скорость темп., Пеленгация)
drawGaugeCard(412, 192, 248, 72, "ТЕМПЕРАТУРА ВОЗДУХА",
(decoder.T > -200 ? nf(decoder.T, 1, 2) + " °C" : "--- °C"), color(255, 190, 90));
drawGaugeCard(668, 192, 195, 72, "ОТН. ВЛАЖНОСТЬ",
(decoder.RH >= 0 ? nf(decoder.RH, 1, 1) + " %" : "--- %"), color(110, 210, 255));
color rateCol = (currentTempRate > 0.2f) ? color(255, 130, 110) : ((currentTempRate < -0.2f) ? color(120, 210, 255) : color(220));
String rateTitle = usePcTimeForRate ? "СКОРОСТЬ ТЕМП. (по ПК)" : "СКОРОСТЬ ТЕМП. (по Зонду)";
drawGaugeCard(871, 192, 255, 72, rateTitle,
(rateWinTemp.size() >= 2 ? ((currentTempRate >= 0 ? "+" : "") + nf(currentTempRate, 1, 2) + " °/мин") : "--- °/мин"), rateCol);
drawGaugeCard(1134, 192, 310, 72, "АЗИМУТ | РАССТОЯНИЕ | УГОЛ",
nf((float)targetAzimuth, 1, 1) + "° | " + nf((float)targetDistKm, 1, 1) + " км | " + nf((float)targetElevation, 1, 0) + "°", color(255, 220, 100));
}
void drawGaugeCard(float x, float y, float w, float h, String title, String val, color valCol) {
fill(21, 25, 31);
stroke(48, 56, 68);
rect(x, y, w, h, 4);
fill(140, 155, 175);
textAlign(LEFT, TOP);
textSize(11);
text(title, x + 10, y + 8);
fill(valCol);
textSize(17);
text(val, x + 10, y + 34);
textSize(13);
}
void drawCharts() {
float chartW = 349.5f;
float chartH = 330;
float yTop = 290;
drawSingleChart(20,                 yTop, chartW, chartH, "ВЫСОТА (м)", histAlt, color(100, 240, 160), " м", false);
drawSingleChart(20 + chartW + 14,   yTop, chartW, chartH, "ТЕМПЕРАТУРА (°C)", histTemp, color(255, 190, 90), "°", false);
drawSingleChart(20 + (chartW+14)*2, yTop, chartW, chartH, "СКОРОСТЬ ТЕМП. (°C/мин)", histTempRate, color(255, 115, 145), "°/м", true);
drawSingleChart(20 + (chartW+14)*3, yTop, chartW, chartH, "ВЛАЖНОСТЬ (%)", histRH, color(110, 210, 255), "%", false);
}
void drawSingleChart(float x, float y, float w, float h, String title, FloatList data, color lineCol, String unit, boolean showZeroLine) {
fill(16, 19, 24);
stroke(55, 65, 80);
rect(x, y, w, h, 6);
fill(190);
textAlign(LEFT, TOP);
text(title, x + 12, y + 10);
if (data.size() < 2) {
fill(110);
textAlign(CENTER, CENTER);
text("Ожидание данных...", x + w / 2, y + h / 2);
return;
}
float minV = data.min();
float maxV = data.max();
if (showZeroLine) {
minV = min(minV, -0.5f);
maxV = max(maxV, 0.5f);
}
if (abs(maxV - minV) < 0.5f) {
minV -= 0.25f;
maxV += 0.25f;
}
float lastVal = data.get(data.size() - 1);
fill(lineCol);
textAlign(RIGHT, TOP);
String prefix = (showZeroLine && lastVal > 0) ? "+" : "";
text(prefix + nf(lastVal, 1, 2) + unit, x + w - 12, y + 10);
float plotX = x + 48;
float plotY = y + 36;
float plotW = w - 60;
float plotH = h - 52;
stroke(38, 45, 56);
fill(120);
textSize(11);
textAlign(RIGHT, CENTER);
for (int i = 0; i <= 4; i++) {
float gy = plotY + (plotH * i) / 4.0f;
line(plotX, gy, plotX + plotW, gy);
float valLabel = lerp(maxV, minV, i / 4.0f);
text(nf(valLabel, 1, showZeroLine ? 1 : 0), plotX - 6, gy);
}
textSize(13);
if (showZeroLine && minV < 0 && maxV > 0) {
float zeroY = map(0.0f, minV, maxV, plotY + plotH, plotY);
stroke(130, 145, 165, 160);
strokeWeight(1.2f);
line(plotX, zeroY, plotX + plotW, zeroY);
}
noFill();
stroke(lineCol);
strokeWeight(1.8f);
beginShape();
for (int i = 0; i < data.size(); i++) {
float px = plotX + (i / (float)(data.size() - 1)) * plotW;
float py = map(data.get(i), minV, maxV, plotY + plotH, plotY);
vertex(px, py);
}
endShape();
strokeWeight(1.0f);
}
void drawBottomPanels() {
// 1. Левая половина (x=20..750) — Журнал приема
fill(14, 16, 20);
stroke(55, 65, 80);
rect(20, 634, 730, 166, 6);
fill(130, 145, 165);
textAlign(LEFT, TOP);
textSize(12);
text("ЖУРНАЛ ПРИЕМА И ДИАГНОСТИКИ (ПОСЛЕДНИЕ 5 СТРОК):", 32, 641);
stroke(40, 48, 58);
line(20, 660, 750, 660);
synchronized (debugLog) {
int y = 668;
for (String line : debugLog) {
if (line.contains("[OK+")) fill(130, 220, 255);
else if (line.contains("[OK]")) fill(100, 240, 140);
else if (line.contains("СБОЙ") || line.contains("ОШИБКА")) fill(255, 110, 110);
else fill(190);
text(trimText(line, 98), 32, y);
y += 24;
}
}
// 2. Правая половина (x=764..1460) — Панель управления SondeHub
fill(24, 29, 36);
stroke(55, 65, 80);
rect(764, 634, 696, 166, 6);
fill(110, 195, 255);
textAlign(LEFT, TOP);
textSize(12);
text("УПРАВЛЕНИЕ SONDEHUB V2 API (ТЕЛЕМЕТРИЯ ЗОНДА И СТАНЦИИ):", 780, 641);
fill(sondeHubEnabled ? color(100, 240, 160) : color(150));
textAlign(RIGHT, TOP);
text("Отправлено пак.: " + shSentPackets, 1444, 641);
stroke(40, 48, 58);
line(764, 660, 1460, 660);
// Кнопки управления
btnSondeHub.label = "Отправка: " + (sondeHubEnabled ? "ВКЛ" : "ВЫКЛ");
btnSondeHub.active = sondeHubEnabled;
btnSondeHub.display();
btnShStationMap.label = "Станция на карте: " + (shUploadStation ? "ДА" : "НЕТ");
btnShStationMap.active = shUploadStation;
btnShStationMap.display();
btnAbout.active = true;
btnAbout.display();
// Статус очереди справа от кнопок
fill(160, 175, 195);
textAlign(LEFT, CENTER);
textSize(12);
text("В очереди: " + shQueue.size() + " пак.", 1236, 688);
// Поле редактирования: Название (позывной) станции
fill(170, 185, 205);
textAlign(LEFT, CENTER);
textSize(13);
text("Позывной станции:", 780, 732);
fill(editingCallsign ? color(35, 50, 70) : color(18, 22, 28));
stroke(editingCallsign ? color(100, 200, 255) : color(75, 90, 110));
rect(935, 718, 220, 28, 4);
fill(255);
textAlign(LEFT, CENTER);
text(shCallsign + (editingCallsign && (frameCount % 30 < 15) ? "|" : ""), 945, 732);
// Поле редактирования: Координаты и высота станции
fill(170, 185, 205);
textAlign(LEFT, CENTER);
text("Коорд. станции (Шир, Долг, м):", 780, 770);
fill(editingStationCoords ? color(35, 50, 70) : color(18, 22, 28));
stroke(editingStationCoords ? color(100, 200, 255) : color(75, 90, 110));
rect(1015, 756, 300, 28, 4);
fill(shUploadStation ? color(255) : color(130));
textAlign(LEFT, CENTER);
text(shStationInputStr + (editingStationCoords && (frameCount % 30 < 15) ? "|" : ""), 1025, 770);
fill(130, 145, 165);
textSize(11);
text("Enter — сохранить", 1326, 770);
textSize(13);
}
void drawAudioDropdown() {
float x = btnAudioDrop.x;
float y = btnAudioDrop.y + btnAudioDrop.h + 2;
float w = 460;
float itemH = 28;
fill(28, 34, 44);
stroke(110, 150, 200);
rect(x, y, w, max(1, inputMixers.size()) * itemH, 4);
for (int i = 0; i < inputMixers.size(); i++) {
float iy = y + i * itemH;
if (mouseX >= x && mouseX <= x + w && mouseY >= iy && mouseY <= iy + itemH) {
fill(50, 80, 120);
noStroke();
rect(x + 1, iy + 1, w - 2, itemH - 2);
}
fill(i == selectedMixerIdx ? color(100, 240, 140) : color(235));
textAlign(LEFT, CENTER);
text((i == selectedMixerIdx ? "✓ " : "  ") + inputMixers.get(i).getName(), x + 10, iy + itemH / 2);
}
}
void addLog(String msg) {
synchronized (debugLog) {
debugLog.add(msg);
if (debugLog.size() > MAX_LOG_LINES) debugLog.remove(0);
}
}
String trimText(String s, int maxLen) {
if (s.length() <= maxLen) return s;
return s.substring(0, maxLen - 2) + "..";
}
void mousePressed() {
// Клик по карточке координат зонда
if (mouseX >= 412 && mouseX <= 660 && mouseY >= 112 && mouseY <= 184) {
copyCoordsToClipboard();
return;
}
// Клик по полю координат наблюдателя (в дашборде)
if (mouseX >= 1242 && mouseX <= 1444 && mouseY >= 68 && mouseY <= 96) {
editingObs = true;
editingCallsign = false;
editingStationCoords = false;
return;
} else if (editingObs) {
editingObs = false;
parseObserverInput(obsInputStr);
}
// Клик по полю позывного станции SondeHub (внизу справа)
if (mouseX >= 935 && mouseX <= 1155 && mouseY >= 718 && mouseY <= 746) {
editingCallsign = true;
editingObs = false;
editingStationCoords = false;
return;
} else if (editingCallsign) {
editingCallsign = false;
if (shCallsign.trim().length() == 0) shCallsign = "MeteoNN";
saveSondeHubConfig();
lastStationUploadMs = 0;
addLog("[SondeHub] Позывной станции сохранен: " + shCallsign);
}
// Клик по полю координат станции SondeHub (внизу справа)
if (mouseX >= 1015 && mouseX <= 1315 && mouseY >= 756 && mouseY <= 784) {
editingStationCoords = true;
editingObs = false;
editingCallsign = false;
return;
} else if (editingStationCoords) {
editingStationCoords = false;
parseStationInput(shStationInputStr);
}
if (dropdownOpen) {
float x = btnAudioDrop.x;
float y = btnAudioDrop.y + btnAudioDrop.h + 2;
float w = 460;
float itemH = 28;
for (int i = 0; i < inputMixers.size(); i++) {
float iy = y + i * itemH;
if (mouseX >= x && mouseX <= x + w && mouseY >= iy && mouseY <= iy + itemH) {
selectedMixerIdx = i;
dropdownOpen = false;
openAudioDevice(selectedMixerIdx);
return;
}
}
dropdownOpen = false;
return;
}
if (btnAudioDrop.isMouseOver()) {
scanAudioDevices();
dropdownOpen = !dropdownOpen;
} else if (btnInvert.isMouseOver()) {
invertSignal = !invertSignal;
} else if (btnGainUp.isMouseOver()) {
signalGain = min(signalGain + 0.5f, 10.0f);
} else if (btnGainDown.isMouseOver()) {
signalGain = max(signalGain - 0.5f, 0.5f);
} else if (btnTimeSrc.isMouseOver()) {
usePcTimeForRate = !usePcTimeForRate;
rateWinTemp.clear();
rateWinTimeSec.clear();
addLog(usePcTimeForRate ? "[INFO] Источник времени для dT/dt и графиков: Часы ПК" : "[INFO] Источник времени для dT/dt и графиков: Время GPS зонда");
} else if (btnSondeHub.isMouseOver()) {
sondeHubEnabled = !sondeHubEnabled;
lastStationUploadMs = 0;
saveSondeHubConfig();
addLog(sondeHubEnabled ? "[SondeHub] Отправка телеметрии ВКЛЮЧЕНА (" + shCallsign + ")" : "[SondeHub] Отправка телеметрии ОСТАНОВЛЕНА");
} else if (btnShStationMap.isMouseOver()) {
shUploadStation = !shUploadStation;
lastStationUploadMs = 0;
saveSondeHubConfig();
addLog(shUploadStation ? "[SondeHub] Отображение станции на карте ВКЛЮЧЕНО" : "[SondeHub] Отображение станции на карте ОТКЛЮЧЕНО");
} else if (btnAbout.isMouseOver()) {
  showAboutDialog();
} else if (btnMap.isMouseOver()) {
copyCoordsToClipboard();
} else if (btnRecord.isMouseOver()) {
recordEnabled = !recordEnabled;
addLog(recordEnabled ? "[INFO] Запись в CSV/KML возобновлена" : "[INFO] Запись в CSV/KML поставлена на паузу");
} else if (btnClear.isMouseOver()) {
histAlt.clear();
histTemp.clear();
histTempRate.clear();
histRH.clear();
rateWinTemp.clear();
rateWinTimeSec.clear();
currentTempRate = 0.0f;
synchronized (kmlCoords) { kmlCoords.clear(); }
decoder.framesOk = 0;
decoder.framesRecovered = 0;
decoder.framesBad = 0;
synchronized (debugLog) { debugLog.clear(); }
initSessionFiles();
addLog("[INFO] Графики очищены, создан новый файл трека.");
}
}
void showAboutDialog() {
  // Запускаем в отдельном потоке, чтобы не замораживать аудио и отрисовку в draw()
  new Thread(new Runnable() {
    public void run() {
      String msg =
        "<html><body style='width: 380px; font-family: sans-serif; font-size: 11px;'>" +
        "<h2 style='margin-bottom: 4px;'>Станция приема МРЗ-Н1. Автор RA3TOX.</h2>" +
        "<p style='color: #555; margin-top: 0;'>Версия 2.6 (Processing / Java)</p>" +
        "<hr>" +
        "<p><b>Возможности программы:</b></p>" +
        "<ul>" +
        "<li>Демодуляция и декодирование телеметрии метеозондов МРЗ-Н1 (включая ревизию SIM68).</li>" +
        "<li>Ввод сигнала с приемника/трансивера на звуковую карту ПК.</li>" +
        "<li>Автоматическое восстановление слабых битов по CRC-16.</li>" +
        "<li>Графики отображения принятой телеметрии.</li>" +
        "<li>Расчет азимута, расстояния и угла места наведения антенны.</li>" +
        "<li>Запись трека в форматах CSV и KML (папка <i>logs</i>).</li>" +
        "<li>Ретрансляция телеметрии зонда и станции в сеть <b>SondeHub V2</b>.</li>" +
        "</ul>" +
        "<p><b>Горячие подсказки:</b><br>" +
        "• Клик по карточке координат зонда копирует их в буфер обмена.<br>" +
        "• Настройки SondeHub сохраняются в <i>sondehub_cfg.txt</i>.</p>" +
        "</body></html>";

      JOptionPane.showMessageDialog(
        null,
        msg,
        "О программе — МРЗ-Н1",
        JOptionPane.INFORMATION_MESSAGE
      );
    }
  }).start();
}
void keyPressed() {
if (!editingCallsign && !editingStationCoords && !editingObs) {
  if (key == CODED && keyCode == java.awt.event.KeyEvent.VK_F1) {
    useDigitalFilter = !useDigitalFilter;
    dspResetRequested = true;
    addLog(useDigitalFilter ? "[DSP] Цифровой фильтр включен (30 Гц – 5 кГц)" : "[DSP] Цифровой фильтр выключен");
    return;
  }
  if (key == CODED && keyCode == java.awt.event.KeyEvent.VK_F2) {
    useAGC = !useAGC;
    dspResetRequested = true;
    addLog(useAGC ? "[DSP] AGC включена" : "[DSP] AGC выключена");
    return;
  }
  if (key == CODED && keyCode == java.awt.event.KeyEvent.VK_F3) {
    dspResetRequested = true;
    addLog("[DSP] Запрошен сброс цифровых фильтров и AGC");
    return;
  }
}
if (editingCallsign) {
if (key == ENTER || key == RETURN) {
editingCallsign = false;
if (shCallsign.trim().length() == 0) shCallsign = "MeteoNN";
saveSondeHubConfig();
lastStationUploadMs = 0;
addLog("[SondeHub] Позывной станции сохранен: " + shCallsign);
} else if (key == BACKSPACE) {
if (shCallsign.length() > 0) {
shCallsign = shCallsign.substring(0, shCallsign.length() - 1);
}
} else if ((key >= '0' && key <= '9') || (key >= 'A' && key <= 'Z') || (key >= 'a' && key <= 'z') || key == '-' || key == '_') {
if (shCallsign.length() < 15) {
shCallsign += key;
}
}
return;
}
if (editingStationCoords) {
if (key == ENTER || key == RETURN) {
editingStationCoords = false;
parseStationInput(shStationInputStr);
} else if (key == BACKSPACE) {
if (shStationInputStr.length() > 0) {
shStationInputStr = shStationInputStr.substring(0, shStationInputStr.length() - 1);
}
} else if ((key >= '0' && key <= '9') || key == '.' || key == ',' || key == '-' || key == ' ') {
if (shStationInputStr.length() < 32) {
shStationInputStr += key;
}
}
return;
}
if (editingObs) {
if (key == ENTER || key == RETURN) {
editingObs = false;
parseObserverInput(obsInputStr);
} else if (key == BACKSPACE) {
if (obsInputStr.length() > 0) {
obsInputStr = obsInputStr.substring(0, obsInputStr.length() - 1);
}
} else if ((key >= '0' && key <= '9') || key == '.' || key == ',' || key == '-' || key == ' ') {
if (obsInputStr.length() < 24) {
obsInputStr += key;
}
}
}
}
void exit() {
  audioRunning = false;
  isRunning = false;
if (audioLine != null) {
audioLine.stop();
audioLine.close();
}
super.exit();
}
// ============================================================================
// ДЕМОДУЛЯТОР (СТАБИЛЬНАЯ ВЕРСИЯ)
// ============================================================================
class RectButton {
float x, y, w, h;
String label;
boolean active = false;
RectButton(float x, float y, float w, float h, String label) {
this.x = x; this.y = y; this.w = w; this.h = h; this.label = label;
}
void display() {
stroke(90, 110, 130);
if (active) fill(35, 125, 75);
else if (isMouseOver()) fill(50, 60, 75);
else fill(34, 40, 50);
rect(x, y, w, h, 4);
fill(240);
textAlign(CENTER, CENTER);
text(label, x + w / 2, y + h / 2);
}
boolean isMouseOver() {
return mouseX >= x && mouseX <= x + w && mouseY >= y && mouseY <= y + h;
}
}

// ============================================================================
// ДОПОЛНИТЕЛЬНЫЙ DSP-ТРАКТ: DC BLOCKER, BIQUAD И МЕДЛЕННАЯ AGC
// ============================================================================
class DCBlocker {
  float r;
  float prevX = 0.0f;
  float prevY = 0.0f;

  DCBlocker(float sampleRate, float cutoffHz) {
    r = (float)Math.exp(-2.0 * Math.PI * cutoffHz / sampleRate);
  }

  float process(float x) {
    float y = x - prevX + r * prevY;
    prevX = x;
    prevY = y;
    return y;
  }

  void reset() {
    prevX = 0.0f;
    prevY = 0.0f;
  }
}

class Biquad {
  float b0 = 1.0f, b1 = 0.0f, b2 = 0.0f;
  float a1 = 0.0f, a2 = 0.0f;
  float x1 = 0.0f, x2 = 0.0f;
  float y1 = 0.0f, y2 = 0.0f;

  void setLowPass(float fs, float fc, float q) {
    float w0 = (float)(2.0 * Math.PI * fc / fs);
    float cw = (float)Math.cos(w0);
    float sw = (float)Math.sin(w0);
    float alpha = sw / (2.0f * q);
    float a0 = 1.0f + alpha;
    b0 = ((1.0f - cw) * 0.5f) / a0;
    b1 = (1.0f - cw) / a0;
    b2 = b0;
    a1 = (-2.0f * cw) / a0;
    a2 = (1.0f - alpha) / a0;
    reset();
  }

  void setHighPass(float fs, float fc, float q) {
    float w0 = (float)(2.0 * Math.PI * fc / fs);
    float cw = (float)Math.cos(w0);
    float sw = (float)Math.sin(w0);
    float alpha = sw / (2.0f * q);
    float a0 = 1.0f + alpha;
    b0 = ((1.0f + cw) * 0.5f) / a0;
    b1 = -(1.0f + cw) / a0;
    b2 = b0;
    a1 = (-2.0f * cw) / a0;
    a2 = (1.0f - alpha) / a0;
    reset();
  }

  float process(float x) {
    float y = b0*x + b1*x1 + b2*x2 - a1*y1 - a2*y2;
    x2 = x1;
    x1 = x;
    y2 = y1;
    y1 = y;
    return y;
  }

  void reset() {
    x1 = x2 = y1 = y2 = 0.0f;
  }
}

class AudioAGC {
  float envelope = 0.0f;
  float gain = 1.0f;
  final float targetRMS = 0.10f;
  final float minGain = 0.5f;
  final float maxGain = 6.0f;
  final float noiseFloorRMS = 0.0010f;
  final float attackAlpha;
  final float releaseAlpha;
  final float gainAlpha;

  AudioAGC(float fs) {
    attackAlpha = (float)(1.0 - Math.exp(-1.0 / (fs * 0.015)));
    releaseAlpha = (float)(1.0 - Math.exp(-1.0 / (fs * 0.250)));
    gainAlpha = (float)(1.0 - Math.exp(-1.0 / (fs * 0.500)));
  }

  float process(float x) {
    float p = x * x;
    float a = p > envelope ? attackAlpha : releaseAlpha;
    envelope += a * (p - envelope);
    float rms = (float)Math.sqrt(Math.max(envelope, 1.0e-12f));

    // Ниже порога AGC не наращивает усиление: это предотвращает
    // бесконтрольное усиление тишины и фонового шума.
    if (rms > noiseFloorRMS) {
      float desired = targetRMS / rms;
      desired = Math.max(minGain, Math.min(maxGain, desired));
      gain += gainAlpha * (desired - gain);
    }
    return x * gain;
  }

  void reset() {
    envelope = 0.0f;
    gain = 1.0f;
  }
}

class MRZDemodulator {
float sampleRate;
float chipRate;
float samplesPerChip;
float phase = 0.0f;
float chipAccumulator = 0.0f;
int chipSampleCount = 0;
float prevSample = 0.0f;
final String MRZ_HEADER     = "10011001100110011001100110011001100110101010";
final String MRZ_HEADER_INV = "01100110011001100110011001100110011001010101";
StringBuilder rawHalfBits = new StringBuilder();
FloatList rawSoftHeader = new FloatList();
final int HEADER_MAX_ERRORS = 3;
final float HEADER_CORRELATION_MIN = 0.80f;
FloatList softChips = new FloatList();
boolean headerLocked = false;
boolean frameInverted = false;
int targetRawBits = 824;
MRZDecoder decoder;
MRZDemodulator(float sampleRate, float chipRate, MRZDecoder decoder) {
this.sampleRate = sampleRate;
this.decoder = decoder;
this.chipRate = chipRate;
this.samplesPerChip = sampleRate / chipRate;
}
void processSample(float s) {
if ((prevSample < 0 && s >= 0) || (prevSample >= 0 && s < 0)) {
  float distToEdge = phase;
  if (distToEdge > samplesPerChip * 0.5f) distToEdge -= samplesPerChip;
  phase -= distToEdge * 0.18f;
}
prevSample = s;
chipAccumulator += s;
chipSampleCount++;
phase += 1.0f;
if (phase >= samplesPerChip) {
  phase -= samplesPerChip;
  // Среднее значение нормализует небольшую вариацию числа отсчетов на чип.
  float energy = chipAccumulator / Math.max(1, chipSampleCount);
  chipAccumulator = 0.0f;
  chipSampleCount = 0;
  onHalfBit(energy);
}
}
void onHalfBit(float energy) {
char chip = (energy >= 0) ? '1' : '0';
if (!headerLocked) {
  rawHalfBits.append(chip);
  rawSoftHeader.append(energy);
  if (rawHalfBits.length() > MRZ_HEADER.length()) rawHalfBits.deleteCharAt(0);
  if (rawSoftHeader.size() > MRZ_HEADER.length()) rawSoftHeader.remove(0);

  if (rawHalfBits.length() == MRZ_HEADER.length() && rawSoftHeader.size() == MRZ_HEADER.length()) {
    String win = rawHalfBits.toString();
    int errNorm = countHammingErrors(win, MRZ_HEADER);
    int errInv = countHammingErrors(win, MRZ_HEADER_INV);
    float corrNorm = softHeaderCorrelation(MRZ_HEADER);
    float corrInv = softHeaderCorrelation(MRZ_HEADER_INV);

    if (errNorm <= HEADER_MAX_ERRORS && corrNorm >= HEADER_CORRELATION_MIN) {
      headerLocked = true;
      frameInverted = false;
      softChips.clear();
      for (int i = 0; i < MRZ_HEADER.length(); i++) softChips.append(MRZ_HEADER.charAt(i) == '1' ? 1.0f : -1.0f);
      rawHalfBits.setLength(0);
      rawSoftHeader.clear();
    } else if (errInv <= HEADER_MAX_ERRORS && corrInv >= HEADER_CORRELATION_MIN) {
      headerLocked = true;
      frameInverted = true;
      softChips.clear();
      for (int i = 0; i < MRZ_HEADER.length(); i++) softChips.append(MRZ_HEADER.charAt(i) == '1' ? 1.0f : -1.0f);
      rawHalfBits.setLength(0);
      rawSoftHeader.clear();
    }
  }
} else {
  float cleanEnergy = frameInverted ? -energy : energy;
  softChips.append(cleanEnergy);
  if (softChips.size() >= targetRawBits) {
    decoder.processSoftFrame(softChips);
    softChips.clear();
    headerLocked = false;
  }
}
}

float softHeaderCorrelation(String header) {
  double dot = 0.0;
  double energy = 0.0;
  for (int i = 0; i < header.length(); i++) {
    float v = rawSoftHeader.get(i);
    float expected = header.charAt(i) == '1' ? 1.0f : -1.0f;
    dot += expected * v;
    energy += v * v;
  }
  if (energy <= 1.0e-20) return 0.0f;
  return (float)(dot / Math.sqrt(header.length() * energy));
}

int countHammingErrors(String a, String b) {
int err = 0;
for (int i = 0; i < a.length(); i++) {
if (a.charAt(i) != b.charAt(i)) err++;
}
return err;
}
}
// ============================================================================
// ДЕКОДЕР МРЗ-Н1 С ВЫБОРОМ ИСТОЧНИКА ВРЕМЕНИ ДЛЯ dT/dt
// ============================================================================
class MRZDecoder {
final int CRCLEN_ECEF = 45;
final int CRCLEN_LATLON = 42;
final int BITS_OFS = 8;
final int pos_CNT1 = 3;
final int pos_TIME = 4;
final int pos_GPSecefX = 8;
final int pos_GPSecefV = 20;
final int pos_GPSnSats = 26;
final int pos_T16 = 29;
final int pos_H16 = 31;
final int pos_CNT2 = 43;
final int pos_CFG = 44;
final int pos_GPSlat = 7;
final int pos_GPSlon = 11;
final int pos_GPSalt = 15;
final int pos_GPSvH = 19;
final int pos_GPSvD = 21;
final double EARTH_a = 6378137.0;
final double EARTH_b = 6356752.31424518;
final double EARTH_a2_b2 = EARTH_a * EARTH_a - EARTH_b * EARTH_b;
final double e2 = EARTH_a2_b2 / (EARTH_a * EARTH_a);
final double ee2 = EARTH_a2_b2 / (EARTH_b * EARTH_b);
int subcnt1, subcnt2;
int yr, mth, day, hrs, min, sec;
int prevSecDay = -1;
long prevPcPointMs = 0;
double lat, lon, alt, vH, vD, vV;
int numSats;
float calA, calB, calC;
float A_adcT, B_adcT, C_adcT;
float A_adcH, B_adcH, C_adcH;
float T = -273.15f, RH = -1.0f;
long snC, snD, mnfDate, verFW;
float batt = -1.0f;
float tMcu = -273.15f;
int framesOk = 0;
int framesRecovered = 0;
int framesBad = 0;
int[] frame = new int[64];
int[] lastGoodFrame = new int[64];
boolean hasGoodFrame = false;
char[] bitStream = new char[512];
float[] bitConfidence = new float[512];
int totalBits = 0;
void extractSoftBits(FloatList softChips, boolean invertBody) {
totalBits = softChips.size() / 2;
for (int i = 0; i < totalBits; i++) {
float s1 = softChips.get(i * 2);
float s2 = softChips.get(i * 2 + 1);
float diff = s1 - s2;
char bit = (diff >= 0) ? '1' : '0';
if (i >= 22 && invertBody) {
bit = (bit == '1') ? '0' : '1';
}
bitStream[i] = bit;
float conf = abs(diff);
if (i >= BITS_OFS + 16 && i < BITS_OFS + 48) {
conf *= 0.45f;
}
bitConfidence[i] = (i < 24) ? 999999.0f : conf;
}
packBitsToBytes();
}
void packBitsToBytes() {
int frmLen = (totalBits - BITS_OFS) / 8;
for (int b = 0; b < min(frmLen, 60); b++) {
int byteVal = 0;
for (int i = 0; i < 8; i++) {
if (bitStream[BITS_OFS + b * 8 + (7 - i)] == '1') {
byteVal |= (1 << i);
}
}
frame[b] = byteVal & 0xFF;
}
}
boolean checkCRC() {
if (frame[0] != 0xAA || frame[1] != 0xBF) return false;
int crcLen = (u2(30) == 0xFFFF) ? CRCLEN_LATLON : CRCLEN_ECEF;
int crcDat = u2(crcLen + 3);
int crcCalc = crc16rev(pos_CNT1, crcLen);
return (crcDat == crcCalc);
}
int tryRecoverWeakBits() {
int maxBit = min(totalBits, BITS_OFS + 50 * 8);
int CAND_COUNT = 16;
int[] weakIdx = new int[CAND_COUNT];
float[] weakVal = new float[CAND_COUNT];
for (int k = 0; k < CAND_COUNT; k++) {
weakIdx[k] = -1;
weakVal[k] = 999999.0f;
}
for (int b = BITS_OFS + 16; b < maxBit; b++) {
float c = bitConfidence[b];
for (int k = 0; k < CAND_COUNT; k++) {
if (c < weakVal[k]) {
for (int m = CAND_COUNT - 1; m > k; m--) {
weakVal[m] = weakVal[m - 1];
weakIdx[m] = weakIdx[m - 1];
}
weakVal[k] = c;
weakIdx[k] = b;
break;
}
}
}
for (int i = 0; i < CAND_COUNT; i++) {
int idx = weakIdx[i];
if (idx < 0) continue;
flipBit(idx);
packBitsToBytes();
if (checkCRC()) return 1;
flipBit(idx);
}
for (int i = 0; i < 8; i++) {
for (int j = i + 1; j < 8; j++) {
int idx1 = weakIdx[i];
int idx2 = weakIdx[j];
if (idx1 < 0 || idx2 < 0) continue;
flipBit(idx1);
flipBit(idx2);
packBitsToBytes();
if (checkCRC()) return 2;
flipBit(idx2);
flipBit(idx1);
}
}
packBitsToBytes();
return 0;
}
void flipBit(int idx) {
bitStream[idx] = (bitStream[idx] == '1') ? '0' : '1';
}
String diagnoseCorruptFrame() {
if (!hasGoodFrame) return "нет эталона (первый пакет)";
int firstDiffByte = -1;
int diffBytesCount = 0;
for (int i = 2; i < 47; i++) {
if (i == 3 || i == 6 || i == 43) continue;
if (frame[i] != lastGoodFrame[i]) {
if (firstDiffByte == -1) firstDiffByte = i;
diffBytesCount++;
}
}
if (firstDiffByte == -1) return "ошибка только в CRC (байты 48-49)";
if (firstDiffByte <= 10) return "сбой в начале (байт " + firstDiffByte + ", АРУ/DC-ступенька)";
if (firstDiffByte <= 32) return "сбой в середине (байт " + firstDiffByte + ", сбитых байт: " + diffBytesCount + ")";
return "сбой в хвосте (байт " + firstDiffByte + ", джиттер/буфер)";
}
void updateTempRate(float tempC, double timeSec) {
if (rateWinTimeSec.size() > 0) {
double dtLast = timeSec - rateWinTimeSec.get(rateWinTimeSec.size() - 1);
if (dtLast <= 0.1 || dtLast > 120.0) {
rateWinTemp.clear();
rateWinTimeSec.clear();
}
}
rateWinTemp.append(tempC);
rateWinTimeSec.add(timeSec);
while (rateWinTimeSec.size() > 2) {
double dt = timeSec - rateWinTimeSec.get(0);
if (dt > 15.0) {
rateWinTemp.remove(0);
rateWinTimeSec.remove(0);
} else {
break;
}
}
if (rateWinTimeSec.size() >= 2) {
double dt = timeSec - rateWinTimeSec.get(0);
if (dt >= 3.0) {
float dTemp = tempC - rateWinTemp.get(0);
currentTempRate = (float)((dTemp / dt) * 60.0);
histTempRate.append(currentTempRate);
if (histTempRate.size() > MAX_HISTORY) histTempRate.remove(0);
}
}
}
void processSoftFrame(FloatList softChips) {
extractSoftBits(softChips, false);
if (frame[0] != 0xAA || frame[1] != 0xBF) {
extractSoftBits(softChips, true);
}
if (frame[0] != 0xAA || frame[1] != 0xBF) {
framesBad++;
return;
}
boolean crcOK = checkCRC();
int fixedBits = 0;
if (!crcOK) {
fixedBits = tryRecoverWeakBits();
if (fixedBits > 0) {
crcOK = true;
framesRecovered++;
}
}
if (crcOK) {
framesOk++;
arraycopy(frame, 0, lastGoodFrame, 0, 64);
hasGoodFrame = true;
int crcLen = (u2(30) == 0xFFFF) ? CRCLEN_LATLON : CRCLEN_ECEF;
int ofs = (crcLen == CRCLEN_ECEF) ? 0 : -3;
parseConfig(ofs);
parseTime();
if (ofs != 0) parseGPSLatLon();
else parseGPSEcef();
parsePTU(ofs);
long nowMs = System.currentTimeMillis();
int secDay = hrs * 3600 + min * 60 + sec;
boolean isNewPoint = usePcTimeForRate ? ((nowMs - prevPcPointMs) >= 900) : (secDay != prevSecDay);
if (isNewPoint) {
prevPcPointMs = nowMs;
prevSecDay = secDay;
if (alt > -500 && alt < 60000) {
histAlt.append((float)alt);
if (histAlt.size() > MAX_HISTORY) histAlt.remove(0);
}
if (T > -120 && T < 80) {
histTemp.append(T);
if (histTemp.size() > MAX_HISTORY) histTemp.remove(0);
double tSec = usePcTimeForRate ? (nowMs / 1000.0) : (double)secDay;
if (!usePcTimeForRate && rateWinTimeSec.size() > 0 && tSec < rateWinTimeSec.get(rateWinTimeSec.size() - 1) - 43200.0) {
tSec += 86400.0;
}
updateTempRate(T, tSec);
}
if (RH >= 0 && RH <= 105) {
histRH.append(RH);
if (histRH.size() > MAX_HISTORY) histRH.remove(0);
}
saveTelemetryPoint();
String tag = (fixedBits > 0) ? ("[OK+" + fixedBits + "bit]") : "[OK]";
addLog(String.format("%s %02d:%02d:%02d UTC | %.5f, %.5f | Alt:%.1fм | T:%.2f°C (dT:%+.2f°/м) | Az:%.1f° (%.1fкм)",
tag, hrs, min, sec, lat, lon, alt, T, currentTempRate, targetAzimuth, targetDistKm));
}
} else {
framesBad++;
String diag = diagnoseCorruptFrame();
addLog("СБОЙ CRC: " + diag + " | " + hex(frame[0],2) + " " + hex(frame[1],2) + " " + hex(frame[2],2) + " " + hex(frame[3],2) + "...");
}
}
int crc16rev(int start, int len) {
int poly = 0xA001;
int rem = 0xFFFF;
for (int i = 0; i < len; i++) {
rem ^= frame[start + i];
for (int j = 0; j < 8; j++) {
if ((rem & 0x0001) != 0) rem = (rem >> 1) ^ poly;
else rem = (rem >> 1);
rem &= 0xFFFF;
}
}
return rem;
}
void parseConfig(int ofs) {
subcnt1 = frame[pos_CNT1];
subcnt2 = frame[pos_CNT2 + ofs];
long cfg32 = u4(pos_CFG + ofs);
float fVal = Float.intBitsToFloat((int)cfg32);
switch (subcnt2) {
case 0x01: calA = fVal; break;
case 0x02: calB = fVal; break;
case 0x03: calC = fVal; break;
case 0x04: A_adcT = fVal; break;
case 0x05: B_adcT = fVal; break;
case 0x06: C_adcT = fVal; break;
case 0x07: A_adcH = fVal; break;
case 0x08: B_adcH = fVal; break;
case 0x09: C_adcH = fVal; break;
case 0x0A: // Напряжение батареи (В)
if (ofs != 0) { // MRZ_H1_SIM68
batt = (float)(((2.0 * cfg32 * 3300.0) / 4095.0) / 1000.0);
} else { // Старая ревизия
batt = (float)((2.9 * cfg32 * 3300.0) / 4095.0 / 1000.0);
}
break;
case 0x0B: // Температура МК (°C)
        double vSense = cfg32 * 3300.0 / 4095.0;
        if (ofs != 0) { // Новый зонд MRZ_H1_SIM68 (V_sense ~ 1258 мВ -> ~26-30 °C)
          tMcu = (float)(25.0 + ((vSense - 1250.0) / 4.23));
        } else { // Старый зонд (V_sense ~ 888 мВ -> ~29 °C)
          tMcu = (float)(25.0 + ((900.0 - vSense) / 3.0));
        }
        break;
case 0x0D: // Серийный номер платы (snC)
if (cfg32 != snC && snC > 0) {
snD = 0;
yr = 0; mth = 0; day = 0;
}
snC = cfg32;
break;
case 0x0E: // Серийный номер штанги датчиков (snD)
if (cfg32 != snD && snD > 0) {
snC = 0;
yr = 0; mth = 0; day = 0;
}
snD = cfg32;
break;
case 0x0F: // Дата производства/калибровки
mnfDate = cfg32;
break;
case 0x10: // Текущая дата GPS
yr = (int)(cfg32 % 100) + 2000;
cfg32 /= 100;
mth = (int)(cfg32 % 100);
cfg32 /= 100;
day = (int)(cfg32 % 100);
break;
}
}
void parseTime() {
hrs = frame[pos_TIME];
min = frame[pos_TIME + 1];
sec = frame[pos_TIME + 2];
}
void parseGPSEcef() {
double[] X = new double[3];
double[] V = new double[3];
for (int k = 0; k < 3; k++) {
X[k] = i4(pos_GPSecefX + 4 * k) / 100.0;
V[k] = i2(pos_GPSecefV + 2 * k) / 100.0;
}
ecef2elli(X);
double phi = Math.toRadians(lat);
double lam = Math.toRadians(lon);
double vN = -V[0]*Math.sin(phi)*Math.cos(lam) - V[1]*Math.sin(phi)*Math.sin(lam) + V[2]*Math.cos(phi);
double vE = -V[0]*Math.sin(lam) + V[1]*Math.cos(lam);
double vU =  V[0]*Math.cos(phi)*Math.cos(lam) + V[1]*Math.cos(phi)*Math.sin(lam) + V[2]*Math.sin(phi);
vH = Math.sqrt(vN * vN + vE * vE);
double dir = Math.toDegrees(Math.atan2(vE, vN));
if (dir < 0) dir += 360.0;
vD = dir;
vV = vU;
numSats = frame[pos_GPSnSats];
}
void ecef2elli(double[] X) {
double lam = Math.atan2(X[1], X[0]);
double p = Math.sqrt(X[0] * X[0] + X[1] * X[1]);
double t = Math.atan2(X[2] * EARTH_a, p * EARTH_b);
double phi = Math.atan2(
X[2] + ee2 * EARTH_b * Math.pow(Math.sin(t), 3),
p - e2 * EARTH_a * Math.pow(Math.cos(t), 3)
);
double R = EARTH_a / Math.sqrt(1.0 - e2 * Math.sin(phi) * Math.sin(phi));
alt = p / Math.cos(phi) - R;
lat = Math.toDegrees(phi);
lon = Math.toDegrees(lam);
}
void parseGPSLatLon() {
lat = i4(pos_GPSlat) * 1e-6;
lon = i4(pos_GPSlon) * 1e-6;
alt = i4(pos_GPSalt) * 1e-2;
vH = i2(pos_GPSvH) / 100.0;
vD = u2(pos_GPSvD) / 100.0;
vV = 0;
numSats = frame[pos_GPSnSats - 3];
}
void parsePTU(int ofs) {
T = i2(pos_T16 + ofs) / 100.0f;
RH = i2(pos_H16 + ofs) / 100.0f;
}
int u2(int idx) {
return (frame[idx] & 0xFF) | ((frame[idx + 1] & 0xFF) << 8);
}
int i2(int idx) {
int val = u2(idx);
return (val & 0x8000) != 0 ? (val - 0x10000) : val;
}
long u4(int idx) {
return ((long)(frame[idx] & 0xFF)) |
((long)(frame[idx + 1] & 0xFF) << 8) |
((long)(frame[idx + 2] & 0xFF) << 16) |
((long)(frame[idx + 3] & 0xFF) << 24);
}
int i4(int idx) {
return (int)u4(idx);
}
}
