import java.net.*;

// === НАСТРОЙКИ SONDEHUB ===
boolean sondeHubEnabled = false;
String shCallsign = "MeteoNN";
boolean shUploadStation = true;
double shStationLat = 56.70000;
double shStationLon = 43.90000;
double shStationAlt = 50.0;
String shStationInputStr = "56.70000, 43.90000, 50";

boolean editingCallsign = false;
boolean editingStationCoords = false;
LinkedBlockingQueue<JSONObject> shQueue = new LinkedBlockingQueue<JSONObject>();
long lastStationUploadMs = 0;
int shSentPackets = 0;
RectButton btnSondeHub, btnShStationMap;

void loadSondeHubConfig() {
  File f = new File(sketchPath("sondehub_cfg.txt"));
  if (f.exists()) {
    String[] lines = loadStrings(f);
    if (lines != null) {
      for (String l : lines) {
        String[] kv = l.split("=", 2);
        if (kv.length != 2) continue;
        String k = kv[0].trim();
        String v = kv[1].trim();
        try {
          if (k.equals("callsign") && v.length() > 0) shCallsign = v;
          else if (k.equals("upload_station")) shUploadStation = Boolean.parseBoolean(v);
          else if (k.equals("station_lat")) shStationLat = Double.parseDouble(v);
          else if (k.equals("station_lon")) shStationLon = Double.parseDouble(v);
          else if (k.equals("station_alt")) shStationAlt = Double.parseDouble(v);
        } catch (Exception e) {}
      }
    }
    shStationInputStr = String.format(Locale.US, "%.5f, %.5f, %.0f", shStationLat, shStationLon, shStationAlt);
  } else {
    saveSondeHubConfig();
  }
}

void saveSondeHubConfig() {
  String[] lines = {
    "callsign=" + shCallsign,
    "upload_station=" + shUploadStation,
    "station_lat=" + String.format(Locale.US, "%.6f", shStationLat),
    "station_lon=" + String.format(Locale.US, "%.6f", shStationLon),
    "station_alt=" + String.format(Locale.US, "%.1f", shStationAlt)
  };
  saveStrings(sketchPath("sondehub_cfg.txt"), lines);
}

void parseStationInput(String s) {
  try {
    String clean = s.replace(";", ",").replace(" ", ",");
    String[] parts = clean.split(",");
    ArrayList<Double> nums = new ArrayList<Double>();
    for (String p : parts) {
      if (p.trim().length() > 0) nums.add(Double.parseDouble(p.trim()));
    }
    if (nums.size() >= 2) {
      shStationLat = nums.get(0);
      shStationLon = nums.get(1);
      if (nums.size() >= 3) shStationAlt = nums.get(2);
      shStationInputStr = String.format(Locale.US, "%.5f, %.5f, %.0f", shStationLat, shStationLon, shStationAlt);
      saveSondeHubConfig();
      lastStationUploadMs = 0;
      addLog("[SondeHub] Координаты станции обновлены: " + shStationInputStr + " м");
    } else {
      throw new Exception();
    }
  } catch (Exception e) {
    shStationInputStr = String.format(Locale.US, "%.5f, %.5f, %.0f", shStationLat, shStationLon, shStationAlt);
    addLog("[ОШИБКА SH] Формат: Широта, Долгота, Высота (56.70000, 43.90000, 50)");
  }
}

String getIsoUtcNow() {
  SimpleDateFormat sdf = new SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US);
  sdf.setTimeZone(TimeZone.getTimeZone("UTC"));
  return sdf.format(new Date());
}

String getSondeIsoUtc() {
  if (decoder.yr > 2000 && decoder.mth >= 1 && decoder.mth <= 12 && decoder.day >= 1 && decoder.day <= 31) {
    return String.format(Locale.US, "%04d-%02d-%02dT%02d:%02d:%02d.000Z",
      decoder.yr, decoder.mth, decoder.day, decoder.hrs, decoder.min, decoder.sec);
  }
  return getIsoUtcNow();
}

void enqueueSondeHubPacket() {
  if (!sondeHubEnabled) return;
  if (Math.abs(decoder.lat) < 0.01 && Math.abs(decoder.lon) < 0.01) return;
  if (decoder.snC == 0 && decoder.snD == 0) return;

  String serialStr = String.format(Locale.US, "%06d-%06d", decoder.snC, decoder.snD);
  int frameNum = (decoder.subcnt1 > 0) ? decoder.subcnt1 : decoder.framesOk;

  JSONObject obj = new JSONObject();
  obj.setString("software_name", "Processing-MRZ-N1");
  obj.setString("software_version", "1.0.0");
  obj.setString("uploader_callsign", shCallsign);
  obj.setString("time_received", getIsoUtcNow());
  obj.setString("datetime", getSondeIsoUtc());
  obj.setString("manufacturer", "Meteo-Radiy");
  obj.setString("type", "MRZ-N1");
  obj.setString("serial", serialStr);
  obj.setInt("frame", frameNum);
  obj.setDouble("lat", decoder.lat);
  obj.setDouble("lon", decoder.lon);
  obj.setDouble("alt", decoder.alt);
  obj.setDouble("vel_h", decoder.vH);
  obj.setDouble("vel_v", decoder.vV);
  obj.setDouble("heading", decoder.vD);
  obj.setInt("sats", decoder.numSats);

  if (decoder.T > -120.0f && decoder.T < 80.0f) {
    obj.setFloat("temp", decoder.T);
  }
  if (decoder.RH >= 0.0f && decoder.RH <= 105.0f) {
    obj.setFloat("humidity", decoder.RH);
  }
  if (decoder.batt > 0.5f && decoder.batt < 15.0f) {
    obj.setFloat("batt", decoder.batt);
  }
  if (decoder.verFW > 0) {
    obj.setInt("fw_version", (int)decoder.verFW);
  }
  if (shUploadStation) {
    JSONArray pos = new JSONArray();
    pos.setDouble(0, shStationLat);
    pos.setDouble(1, shStationLon);
    pos.setDouble(2, shStationAlt);
    obj.setJSONArray("uploader_position", pos);
  }

  if (shQueue.size() > 200) shQueue.poll();
  shQueue.offer(obj);
}

void startSondeHubThread() {
  Thread shThread = new Thread(new Runnable() {
    public void run() {
      while (isRunning) {
        try {
          Thread.sleep(10000);
          if (!sondeHubEnabled) {
            shQueue.clear();
            continue;
          }

          long now = System.currentTimeMillis();
          if (shUploadStation && (now - lastStationUploadMs > 120000)) {
            if (uploadStationPosition()) {
              lastStationUploadMs = now;
            }
          }

          if (shQueue.isEmpty()) continue;

          ArrayList<JSONObject> batch = new ArrayList<JSONObject>();
          shQueue.drainTo(batch, 50);
          if (batch.size() == 0) continue;

          JSONArray payload = new JSONArray();
          for (int i = 0; i < batch.size(); i++) {
            payload.setJSONObject(i, batch.get(i));
          }

          String host = "https:" + "//api.v2." + "sondehub.org";
          String urlTelemetry = host + "/sondes/telemetry";
          int code = sendHttpPut(urlTelemetry, payload.toString());
          if (code == 200) {
            shSentPackets += batch.size();
            addLog("[OK+SH] Отправлено в SondeHub: " + batch.size() + " пак. (всего: " + shSentPackets + ")");
          } else {
            addLog("[ОШИБКА SH] Сервер вернул код: " + code);
          }
        } catch (Exception e) {
          addLog("[ОШИБКА SH] " + e.getMessage());
        }
      }
    }
  });
  shThread.setDaemon(true);
  shThread.start();
}

boolean uploadStationPosition() {
  JSONObject obj = new JSONObject();
  obj.setString("software_name", "radiosonde_auto_rx");
  obj.setString("software_version", "1.0.0-MRZ");
  obj.setString("uploader_callsign", shCallsign);
  obj.setString("uploader_antenna", "GP");
  obj.setString("uploader_radio", "SDR");
  obj.setBoolean("mobile", false);

  JSONArray pos = new JSONArray();
  pos.setDouble(0, shStationLat);
  pos.setDouble(1, shStationLon);
  pos.setDouble(2, shStationAlt);
  obj.setJSONArray("uploader_position", pos);

  String host = "https:" + "//api.v2." + "sondehub.org";
  String urlListeners = host + "/listeners";
  int code = sendHttpPut(urlListeners, obj.toString());
  if (code == 200) {
    addLog("[OK+SH] Позиция станции " + shCallsign + " обновлена на карте");
    return true;
  }
  return false;
}

int sendHttpPut(String urlStr, String jsonBody) {
  HttpURLConnection conn = null;
  try {
    URL url = new URL(urlStr);
    conn = (HttpURLConnection) url.openConnection();
    conn.setRequestMethod("PUT");
    conn.setConnectTimeout(6000);
    conn.setReadTimeout(6000);
    conn.setDoOutput(true);
    conn.setRequestProperty("Content-Type", "application/json");
    conn.setRequestProperty("Accept", "text/plain");
    conn.setRequestProperty("User-Agent", "Processing-MRZ-N1/1.0");

    byte[] out = jsonBody.getBytes("UTF-8");
    OutputStream os = conn.getOutputStream();
    os.write(out);
    os.flush();
    os.close();

    int status = conn.getResponseCode();
    if (status != 200) {
      InputStream err = conn.getErrorStream();
      if (err != null) {
        BufferedReader br = new BufferedReader(new InputStreamReader(err, "UTF-8"));
        String errLine = br.readLine();
        if (errLine != null) addLog("[SH Ответ " + status + "] " + trimText(errLine, 60));
        br.close();
      }
    }
    return status;
  } catch (Exception e) {
    addLog("[СБОЙ SH] Сеть: " + e.getMessage());
    return -1;
  } finally {
    if (conn != null) conn.disconnect();
  }
}
