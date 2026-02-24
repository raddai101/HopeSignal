class BluetoothConstants {
  static const String serviceUuid = "4fafc201-1fb5-459e-8fcc-c5c9c331914b";
  // ESP32 reçoit (App envoie)
  static const String audioWriteUuid = "beb5483e-36e1-4688-b7f5-ea07361b26a8";
  // App reçoit (ESP32 envoie)
  static const String audioNotifyUuid = "cba1d466-344c-4be3-ab3f-189f80dd7518";
  // Total packet size sent over BLE to ESP32 (includes 2 bytes header)
  // RF433 module can transmit max ~59 bytes, so keep BLE packet at 50 bytes
  // Header: 1 byte flag (0=more, 1=last), 1 byte sequence number
  static const int chunkSize = 50;
}