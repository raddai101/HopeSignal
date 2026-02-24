import 'dart:async';
import 'dart:io';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:record/record.dart';
import 'package:audioplayers/audioplayers.dart' as ap; 
import 'package:path_provider/path_provider.dart';
import 'audio_event.dart';
import 'audio_state.dart';
import '../../../core/constants/bluetooth_constants.dart';

class AudioBloc extends Bloc<AudioEvent, AudioState> {
  final AudioRecorder _recorder = AudioRecorder();
  final ap.AudioPlayer _audioPlayer = ap.AudioPlayer();
  Timer? _recordingTimer;
  int _currentDuration = 0;
  final List<int> _receivedBytes = [];
  StreamSubscription? _notifySubscription;

  AudioBloc() : super(AudioInitial()) {
      const int ACK = 0x06;
      const int NAK = 0x15;
      const int maxRetries = 5;
      const ackTimeout = Duration(milliseconds: 400);
    
    on<StartRecordingEvent>((event, emit) async {
      try {
        if (await _recorder.hasPermission()) {
          final directory = await getTemporaryDirectory();
          final path = '${directory.path}/audio_input.m4a';
          
          await _recorder.start(
            const RecordConfig(
              encoder: AudioEncoder.aacLc, 
              bitRate: 16000,
              sampleRate: 16000,
            ), 
            path: path
          );
          
          _currentDuration = 0;
          emit(RecordingState(0));

          _recordingTimer?.cancel();
          _recordingTimer = Timer.periodic(const Duration(seconds: 1), (t) {
            _currentDuration++;
            if (_currentDuration <= 10) {
              add(UpdateRecordingProgressEvent(_currentDuration));
            } else {
              add(StopRecordingEvent(event.connectedDevice));
            }
          });
        }
      } catch (e) {
        emit(AudioError("Erreur micro : $e"));
      }
    });

    on<UpdateRecordingProgressEvent>((event, emit) {
      emit(RecordingState(event.duration));
    });

    on<StopRecordingEvent>((event, emit) async {
      _recordingTimer?.cancel();
      try {
        final path = await _recorder.stop();
        if (path != null && event.connectedDevice != null) {
          final bytes = await File(path).readAsBytes();
          add(SendAudioToESP32Event(bytes, event.connectedDevice!));
        }
      } catch (e) {
        emit(AudioError("Erreur sauvegarde"));
      }
    });

    on<SendAudioToESP32Event>((event, emit) async {
      emit(SendingState(0.0));
      try {
        List<BluetoothService> services = await event.connectedDevice.discoverServices();
        
        var audioService = services.firstWhere(
          (s) => s.uuid.toString().toLowerCase() == BluetoothConstants.serviceUuid.toLowerCase()
        );
        var writeChar = audioService.characteristics.firstWhere(
          (c) => c.uuid.toString().toLowerCase() == BluetoothConstants.audioWriteUuid.toLowerCase()
        );

        final data = event.audioBytes;
        final int totalSize = data.length;
        // Reserve 3 bytes for header+crc: [flag, seq, crc]
        final int packetPayloadSize = BluetoothConstants.chunkSize - 3;

        int seq = 0;
        int totalFailures = 0;
        const int maxTotalFailures = 3; // abandon after 3 failed packets

        // Find notify characteristic to receive ACK/NAK
        var notifyChar = audioService.characteristics.firstWhere(
          (c) => c.uuid.toString().toLowerCase() == BluetoothConstants.audioNotifyUuid.toLowerCase()
        );

        // Prepare ack listener map
        final Map<int, Completer<bool>> pendingAcks = {};
        await notifyChar.setNotifyValue(true);
        StreamSubscription? ackSub;
        ackSub = notifyChar.onValueReceived.listen((value) {
          if (value.length >= 2) {
            final code = value[0];
            final seqAck = value[1];
            final c = pendingAcks[seqAck];
            if (c != null && !c.isCompleted) {
              if (code == ACK) {
                c.complete(true);
              } else if (code == NAK) {
                c.complete(false);
              }
            }
          }
        });

        for (int i = 0; i < totalSize; i += packetPayloadSize) {
            final int end = (i + packetPayloadSize < totalSize) ? i + packetPayloadSize : totalSize;
            final payload = data.sublist(i, end);

            final bool isLast = end >= totalSize;
            final int flag = isLast ? 1 : 0;

            int retries = 0;
            bool success = false;
            while (retries < maxRetries && !success) {
              final packet = <int>[];
              packet.add(flag);
              packet.add(seq & 0xFF);
              packet.addAll(payload);

              final crc = _crc8(payload);
              packet.add(crc & 0xFF);

              final completer = Completer<bool>();
              pendingAcks[seq & 0xFF] = completer;

              await writeChar.write(packet, withoutResponse: true);

              try {
                final ackOk = await completer.future.timeout(ackTimeout);
                if (ackOk == true) {
                  success = true;
                  emit(SendingStatusState(i / totalSize, lastAck: 'ACK $seq', retransmissions: retries, failures: totalFailures));
                  pendingAcks.remove(seq & 0xFF);
                } else {
                  retries++;
                  emit(SendingStatusState(i / totalSize, lastAck: 'NAK $seq', retransmissions: retries, failures: totalFailures));
                  pendingAcks.remove(seq & 0xFF);
                }
              } catch (_) {
                // timeout
                retries++;
                emit(SendingStatusState(i / totalSize, lastAck: 'TIMEOUT $seq', retransmissions: retries, failures: totalFailures));
                pendingAcks.remove(seq & 0xFF);
              }
            }

            if (!success) {
              totalFailures++;
              if (totalFailures >= maxTotalFailures) {
                await ackSub?.cancel();
                emit(AudioError('Abandon envoi après $totalFailures échecs'));
                return;
              }
            }

            emit(SendingStatusState(i / totalSize, lastAck: '', retransmissions: 0, failures: totalFailures));
            seq = (seq + 1) & 0xFF;
          }
        
        await ackSub?.cancel();
        emit(SendingStatusState(1.0, lastAck: 'DONE', retransmissions: 0, failures: totalFailures));
        add(ListenToESP32AudioEvent(event.connectedDevice));
      } catch (e) {
        emit(AudioError("Échec envoi : $e"));
      }
    });

    on<ListenToESP32AudioEvent>((event, emit) async {
      try {
        List<BluetoothService> services = await event.connectedDevice.discoverServices();
        var audioService = services.firstWhere(
          (s) => s.uuid.toString().toLowerCase() == BluetoothConstants.serviceUuid.toLowerCase()
        );
        var notifyChar = audioService.characteristics.firstWhere(
          (c) => c.uuid.toString().toLowerCase() == BluetoothConstants.audioNotifyUuid.toLowerCase()
        );

        await notifyChar.setNotifyValue(true);
        _receivedBytes.clear();

        _notifySubscription?.cancel();
        _notifySubscription = notifyChar.onValueReceived.listen((value) {
          // Protocol: [flag(1), seq(1), payload...]
          if (value.isNotEmpty && value.length >= 2) {
            final flag = value[0];
            // final seq = value[1]; // sequence can be used for checks later
            final payload = value.sublist(2);
            if (payload.isNotEmpty) {
              _receivedBytes.addAll(payload);
              add(UpdateReceivingProgressEvent(_receivedBytes.length));
            }
            if (flag == 1) {
              // Last packet received
              add(ProcessReceivedAudioEvent());
            }
          }
        });
        emit(ReceivingState(0));
      } catch (e) { 
        emit(AudioError("Erreur réception : $e")); 
      }
    });

    on<UpdateReceivingProgressEvent>((event, emit) {
      emit(ReceivingState(event.receivedLength));
    });

    on<ProcessReceivedAudioEvent>((event, emit) async {
      emit(DecompressingState());
      try {
        final directory = await getTemporaryDirectory();
        final file = File('${directory.path}/received_audio.m4a');
        await file.writeAsBytes(_receivedBytes);
        emit(ReadyToPlayState(file.path));
      } catch (e) {
        emit(AudioError("Erreur traitement audio"));
      }
    });

    on<ResetAudioEvent>((event, emit) {
      _receivedBytes.clear();
      emit(AudioInitial());
    });
  }

  @override
  Future<void> close() {
    _notifySubscription?.cancel();
    _recordingTimer?.cancel();
    _audioPlayer.dispose();
    _recorder.dispose();
    return super.close();
  }
}

int _crc8(List<int> data) {
  int crc = 0;
  for (final b in data) {
    crc ^= b & 0xFF;
    for (int i = 0; i < 8; i++) {
      if ((crc & 0x80) != 0) {
        crc = ((crc << 1) ^ 0x07) & 0xFF;
      } else {
        crc = (crc << 1) & 0xFF;
      }
    }
  }
  return crc & 0xFF;
}