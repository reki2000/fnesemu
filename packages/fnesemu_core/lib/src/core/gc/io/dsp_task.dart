import 'dart:typed_data';

import '../../../util/crc32.dart';
import '../../../util/state.dart';
import 'dsp.dart';

/// The task protocol of a DSP microcode, without the work of the task.
///
/// The protocol is read from the uploaded microcode (its stores to the
/// mailbox and interrupt registers DMBH, DMBL and DIRQ) and from the task
/// manager of the CPU side:
///
/// - after its init vector a task sends 0xDCD10000, after its resume
///   vector 0xDCD10001, each with DSPINT;
/// - a task waits for a request: a mail whose high half is [request],
///   followed by one mail with an address;
/// - when the request is done it sends [reply] (0xDCD10002, a yield point,
///   or 0xDCD10003, done) with DSPINT and waits for the CPU's answer;
/// - the answer 0xCDD10003 continues the task, 0xCDD10001 stops it and
///   returns the DSP to the loader ([GcDspTaskLoader]) that receives the
///   next task.
///
/// The work of the request (mixing, a computation) is not done; the
/// result in memory stays as the CPU left it. The delays are assumed.
class GcDspTaskProgram extends GcDspProgram {
  static const initMail = 0xdcd10000,
      resumeMail = 0xdcd10001,
      yieldMail = 0xdcd10002,
      doneMail = 0xdcd10003;
  static const continueAnswer = 0xcdd10003, switchAnswer = 0xcdd10001;

  /// CPU clocks from the start of the task to its first mail (assumed).
  static const startClocks = 20000;

  /// CPU clocks from a request to its reply (assumed).
  static const requestClocks = 20000;

  /// The DSP address the task resumes at.
  final int resumeVector;

  /// The high half of the first mail of a request.
  final int request;

  /// The mail sent when a request is done.
  final int reply;

  /// The mails the task sends without DSPINT after its first mail.
  final List<int> startMails;

  /// The mail to send when [_countdown] reaches zero, or 0.
  int _pending = 0;
  int _countdown = 0;

  /// True while the address mail of a request is expected.
  bool _wantAddress = false;

  /// The mails from the CPU, for the debugger.
  final mails = <int>[];

  GcDspTaskProgram(
      {required this.resumeVector,
      required this.request,
      required this.reply,
      this.startMails = const []});

  @override
  void start(GcDspMicrocode code) {
    _pending = code.entry == resumeVector ? resumeMail : initMail;
    _countdown = startClocks;
  }

  @override
  void mail(int value) {
    if (mails.length >= 1024) mails.removeAt(0);
    mails.add(value);
    if (_wantAddress) {
      _wantAddress = false;
      _pending = reply;
      _countdown = requestClocks;
    } else if (value >>> 16 == request) {
      _wantAddress = true;
    } else if (value == switchAnswer) {
      host.enterLoader();
    }
  }

  @override
  void tick(int cpuClocks) {
    if (_pending == 0) return;
    _countdown -= cpuClocks;
    if (_countdown > 0) return;
    host.send(_pending);
    host.raiseDspInt();
    if (_pending == initMail || _pending == resumeMail) {
      startMails.forEach(host.send);
    }
    _pending = 0;
  }

  @override
  void save(StateWriter s) {
    s.ints([_pending, _countdown, _wantAddress ? 1 : 0]);
    s.ints(mails);
  }

  @override
  void load(StateReader s) {
    final f = s.fields(3, 'gc-dsp-task');
    _pending = f[0];
    _countdown = f[1];
    _wantAddress = f[2] != 0;
    mails
      ..clear()
      ..addAll(s.ints());
  }
}

/// The DSP between two tasks: it takes the ten mails with which the task
/// manager of the CPU switches tasks and starts the next task.
///
/// The mails are read from the CPU side: the main memory address, length
/// and DSP address where the stopped task's data memory is saved (zero
/// when there is none), the main memory address, length and DSP address
/// of the next task's code, its start vector, and the main memory
/// address, length and DSP address of the data memory it restores (zero
/// when it starts afresh).
class GcDspTaskLoader extends GcDspProgram {
  final void Function(GcDspMicrocode) onStart;
  final _mails = <int>[];

  GcDspTaskLoader(this.onStart);

  @override
  void mail(int value) {
    _mails.add(value & 0xffffffff);
    if (_mails.length < 10) return;
    final m = List.of(_mails);
    _mails.clear();
    final ram = host.bus.ram;
    final start = (m[3] & 0x01ffffff).clamp(0, ram.length);
    final end = (start + m[4]).clamp(start, ram.length);
    final hash = crc32(Uint8List.sublistView(ram, start, end));
    onStart(GcDspMicrocode(
        m[3], end - start, m[5] & 0xffff, 0, m[6] & 0xffff, hash));
  }

  @override
  void tick(int cpuClocks) {}

  @override
  void save(StateWriter s) => s.ints(_mails);

  @override
  void load(StateReader s) {
    _mails
      ..clear()
      ..addAll(s.ints());
  }
}

/// A task that takes commands of several words and acknowledges each.
///
/// Read from such a task's microcode and from the library of the CPU side:
/// the CPU sends the number of words of a command, raises PIINT and sends
/// the words. When the command is done the task sends 0xDCD10004 with
/// DSPINT, then a mail of [replyHigh] in the high half and the high half
/// of the command's first word in the low half, without DSPINT. The CPU
/// matches the low half against the commands it waits for. The start is
/// that of [GcDspTaskProgram]. The commands are not executed.
class GcDspCommandTaskProgram extends GcDspTaskProgram {
  static const requestMail = 0xdcd10004;

  final int replyHigh;

  int _wordsLeft = 0, _first = -1;

  GcDspCommandTaskProgram(
      {required this.replyHigh, super.startMails = const []})
      : super(resumeVector: -1, request: -1, reply: requestMail);

  @override
  void mail(int value) {
    if (mails.length >= 1024) mails.removeAt(0);
    mails.add(value);
    if (value == GcDspTaskProgram.switchAnswer && _wordsLeft == 0) {
      host.enterLoader();
      return;
    }
    if (_wordsLeft == 0) {
      // a count of words; a command has a few words
      if (value > 0 && value < 0x100) {
        _wordsLeft = value;
        _first = -1;
      }
      return;
    }
    if (_first < 0) _first = value;
    if (--_wordsLeft == 0) {
      _pending = requestMail;
      _countdown = GcDspTaskProgram.requestClocks;
    }
  }

  @override
  void tick(int cpuClocks) {
    final sent = _pending;
    super.tick(cpuClocks);
    if (sent == requestMail && _pending == 0) {
      host.send(replyHigh << 16 | _first >>> 16);
    }
  }

  @override
  void save(StateWriter s) {
    super.save(s);
    s.ints([_wordsLeft, _first]);
  }

  @override
  void load(StateReader s) {
    super.load(s);
    final f = s.fields(2, 'gc-dsp-command');
    _wordsLeft = f[0];
    _first = f[1];
  }
}
