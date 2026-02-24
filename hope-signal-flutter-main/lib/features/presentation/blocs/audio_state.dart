abstract class AudioState {}

class AudioInitial extends AudioState {}

class RecordingState extends AudioState {
  final int duration;
  RecordingState(this.duration);
}

class CompressingState extends AudioState {
  final double progress;
  CompressingState(this.progress);
}

class SendingState extends AudioState {
  final double progress;
  SendingState(this.progress);
}

class SendingStatusState extends AudioState {
  final double progress;
  final String lastAck; // e.g. 'ACK 12' or 'NAK 5' or ''
  final int retransmissions; // last packet retransmissions
  final int failures; // total failed packets so far

  SendingStatusState(this.progress, {this.lastAck = '', this.retransmissions = 0, this.failures = 0});
}

class ReceivingState extends AudioState {
  final int receivedLength;
  ReceivingState(this.receivedLength);
}

class DecompressingState extends AudioState {}

class ReadyToPlayState extends AudioState {
  final String filePath;
  ReadyToPlayState(this.filePath);
}

class AudioError extends AudioState {
  final String message;
  AudioError(this.message);
}