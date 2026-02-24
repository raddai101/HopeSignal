#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <RH_ASK.h>
#include <SPI.h>

// CRC8 (poly 0x07, init 0x00)
uint8_t crc8(const uint8_t *buf, size_t len) {
  uint8_t crc = 0;
  for (size_t i = 0; i < len; i++) {
    crc ^= buf[i];
    for (uint8_t j = 0; j < 8; j++) {
      if (crc & 0x80) crc = (uint8_t)((crc << 1) ^ 0x07);
      else crc = (uint8_t)(crc << 1);
    }
  }
  return crc;
}

// ================= UUIDs =================
#define SERVICE_UUID            "4fafc201-1fb5-459e-8fcc-c5c9c331914b"
#define CHAR_WRITE_UUID         "beb5483e-36e1-4688-b7f5-ea07361b26a8"
#define CHAR_NOTIFY_UUID        "cba1d466-344c-4be3-ab3f-189f80dd7518"

// ================= RF433 =================
RH_ASK rfDriver(2000, 27, 12, 0);

// ================= BLE =================
BLECharacteristic *writeCharacteristic;
BLECharacteristic *notifyCharacteristic;
bool deviceConnected = false;

// ================= CALLBACK CONNEXION =================
class ServerCallbacks : public BLEServerCallbacks {

  void onConnect(BLEServer* pServer) {
    deviceConnected = true;
    Serial.println("✅ App CONNECTÉE");
  }

  void onDisconnect(BLEServer* pServer) {
    deviceConnected = false;
    Serial.println("❌ App DÉCONNECTÉE");
    BLEDevice::startAdvertising();
  }
};

// ================= CALLBACK WRITE =================
class WriteCallbacks : public BLECharacteristicCallbacks {

  void onWrite(BLECharacteristic *pCharacteristic) {

    std::string rxValue = pCharacteristic->getValue();

    if (rxValue.length() > 0) {

      Serial.print("📥 BLE reçu: ");
      Serial.println(rxValue.length());
      // Protocol: [flag(1), seq(1), payload..., crc(1)]
      if (rxValue.length() >= 3) {
        const uint8_t *data = (const uint8_t*)rxValue.data();
        size_t total = rxValue.length();
        uint8_t flag = data[0];
        uint8_t seq = data[1];
        uint8_t crcReceived = data[total - 1];
        const uint8_t *payload = data + 2;
        size_t payloadLen = total - 3; // minus flag, seq, crc

        uint8_t crcCalc = crc8(payload, payloadLen);

        if (crcCalc == crcReceived) {
          // forward full packet over RF (so remote receiver ESP32 will verify and notify its app)
          rfDriver.send((uint8_t*)rxValue.data(), rxValue.length());
          rfDriver.waitPacketSent();
          Serial.println("📡 Envoyé RF433 (CRC OK)");
          // Do not send immediate BLE ACK here: the remote ESP32 will reply over RF with ACK/NAK,
          // the bridge will receive it and forward to the app via BLE notify.
        } else {
          Serial.println("⚠️ CRC ERROR - packet invalid from app");
          // send NAK back to app immediately over BLE
          if (deviceConnected) {
            uint8_t nak[2] = {0x15, seq}; // NAK, seq
            notifyCharacteristic->setValue(nak, 2);
            notifyCharacteristic->notify();
            Serial.println("🔄 NAK envoyé (BLE) au client");
          }
        }
      } else {
        Serial.println("⚠️ Packet trop court, ignoré");
      }
    }
  }
};

void setup() {

  Serial.begin(115200);
  Serial.println("🚀 ESP32 BLE + RF433");

  // ================= INIT RF =================
  if (!rfDriver.init()) {
    Serial.println("❌ RF433 init failed");
  } else {
    Serial.println("📡 RF433 prêt");
  }

  // ================= INIT BLE =================
  BLEDevice::init("ESP32-BRIDGE");

  BLEServer *pServer = BLEDevice::createServer();
  pServer->setCallbacks(new ServerCallbacks());

  BLEService *pService = pServer->createService(SERVICE_UUID);

  // WRITE (App -> ESP32)
  writeCharacteristic = pService->createCharacteristic(
                          CHAR_WRITE_UUID,
                          BLECharacteristic::PROPERTY_WRITE |
                          BLECharacteristic::PROPERTY_WRITE_NR
                        );

  writeCharacteristic->setCallbacks(new WriteCallbacks());

  // NOTIFY (ESP32 -> App)
  notifyCharacteristic = pService->createCharacteristic(
                           CHAR_NOTIFY_UUID,
                           BLECharacteristic::PROPERTY_NOTIFY
                         );

  notifyCharacteristic->addDescriptor(new BLE2902());

  pService->start();

  // ================= ADVERTISING PROPRE =================
  BLEAdvertising *pAdvertising = BLEDevice::getAdvertising();
  pAdvertising->addServiceUUID(SERVICE_UUID);
  pAdvertising->setScanResponse(true);
  pAdvertising->setMinPreferred(0x06);
  pAdvertising->setMinPreferred(0x12);

  BLEDevice::startAdvertising();

  Serial.println("📡 En attente connexion...");
}

void loop() {

  // ================= RECEPTION RF433 =================
  uint8_t buf[200];
  uint8_t buflen = sizeof(buf);

  if (rfDriver.recv(buf, &buflen)) {

    Serial.print("📡 RF reçu: ");
    Serial.println(buflen);
    if (buflen == 2) {
      // ACK/NAK from remote: forward to connected BLE client
      if (deviceConnected) {
        notifyCharacteristic->setValue(buf, buflen);
        notifyCharacteristic->notify();
        Serial.println("🔄 ACK/NAK -> BLE envoyé");
      }
    } else if (buflen >= 3) {
      // Data packet: [flag, seq, payload..., crc]
      uint8_t flag = buf[0];
      uint8_t seq = buf[1];
      uint8_t crcReceived = buf[buflen - 1];
      uint8_t *payload = buf + 2;
      size_t payloadLen = buflen - 3;

      uint8_t crcCalc = crc8(payload, payloadLen);
      if (crcCalc == crcReceived) {
        // Good packet: forward to BLE client and ACK back via RF
        if (deviceConnected) {
          notifyCharacteristic->setValue(buf, buflen);
          notifyCharacteristic->notify();
          Serial.println("🔄 RF -> BLE envoyé (CRC OK)");
        }
        // send ACK back to sender over RF
        uint8_t ackRF[2] = {0x06, seq};
        rfDriver.send(ackRF, 2);
        rfDriver.waitPacketSent();
        Serial.println("🔁 ACK envoyé par RF");
      } else {
        Serial.println("⚠️ CRC ERROR - packet dropped");
        // send NAK back
        uint8_t nakRF[2] = {0x15, seq};
        rfDriver.send(nakRF, 2);
        rfDriver.waitPacketSent();
        Serial.println("🔁 NAK envoyé par RF");
      }
    } else {
      Serial.println("⚠️ Packet trop court, ignoré");
    }
  }
}
