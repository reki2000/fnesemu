import 'dart:typed_data';

import '../../../util/crc32.dart';
import '../../../util/int.dart';
import '../../../util/state.dart';
import 'dsp.dart';
import 'dsp_voices.dart';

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
/// The work of the request is done by [work] when it is given (it gets the
/// low half of the request mail and the address); otherwise the result in
/// memory stays as the CPU left it. The delays are assumed.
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

  /// The mails the task sends without DSPINT after its init mail.
  final List<int> startMails;

  /// Does the work of a request, called with the low half of the request
  /// mail and the address mail.
  final void Function(GcDspHost host, int value, int address)? work;

  /// The low half of the last request mail.
  int _requestValue = 0;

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
      this.startMails = const [],
      this.work});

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
      work?.call(host, _requestValue, value);
      _pending = reply;
      _countdown = requestClocks;
    } else if (value >>> 16 == request) {
      _wantAddress = true;
      _requestValue = value.mask16;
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
    if (_pending == initMail) {
      startMails.forEach(host.send);
    }
    _pending = 0;
  }

  @override
  void save(StateWriter s) {
    // The request value shares the field of the flag (older states: 0/1).
    s.ints([_pending, _countdown, _wantAddress ? 1 | _requestValue << 1 : 0]);
    s.ints(mails);
  }

  @override
  void load(StateReader s) {
    final f = s.fields(3, 'gc-dsp-task');
    _pending = f[0];
    _countdown = f[1];
    _wantAddress = f[2] != 0;
    _requestValue = f[2] >> 1;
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
    _mails.add(value.mask32);
    if (_mails.length < 10) return;
    final m = List.of(_mails);
    _mails.clear();
    final ram = host.bus.ram;
    final start = (m[3] & 0x01ffffff).clamp(0, ram.length);
    final end = (start + m[4]).clamp(start, ram.length);
    final hash = crc32(Uint8List.sublistView(ram, start, end));
    onStart(GcDspMicrocode(
        m[3], end - start, m[5].mask16, 0, m[6].mask16, hash));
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
///
/// A first mail whose low half is zero is a sync: the task takes the two
/// mails after it as one message instead of a command.
///
/// A command whose first word has [passCommand] in its high byte runs as
/// many passes as its low byte (bits 16-23) says. Each pass waits for a
/// sync and then sends 0xDCD10004 and `replyHigh << 16 | 0xff00 | n`
/// for the n-th pass. After the last pass the task sends 0xDCD10005 with
/// DSPINT and waits for the CPU's answer: 0xCDD10003 continues the task,
/// 0xCDD10001 stops it for the next task, as after a yield. This is the
/// point where the task manager of the CPU side switches to a task added
/// while this one runs.
class GcDspCommandTaskProgram extends GcDspTaskProgram {
  static const requestMail = 0xdcd10004, switchPointMail = 0xdcd10005;

  final int replyHigh;

  /// The high byte of the first word of a command that runs passes, or -1.
  final int passCommand;

  int _wordsLeft = 0, _first = -1;

  /// The mails left of a sync message.
  int _syncLeft = 0;

  /// The passes of the running command and the passes done.
  int _passes = 0, _pass = 0;

  /// True while the task waits for the answer to 0xDCD10005.
  bool _waitAnswer = false;

  /// Does the work of the commands and the passes, when given.
  final GcDspCommandWork? commandWork;

  /// The words of the command being received.
  final _words = <int>[];

  GcDspCommandTaskProgram(
      {required this.replyHigh,
      this.passCommand = -1,
      super.resumeVector = -1,
      super.startMails = const [],
      this.commandWork})
      : super(request: -1, reply: requestMail);

  int _syncFirst = 0;

  void _schedule(int mail) {
    _pending = mail;
    _countdown = GcDspTaskProgram.requestClocks;
  }

  @override
  void mail(int value) {
    if (mails.length >= 1024) mails.removeAt(0);
    mails.add(value);
    if (_waitAnswer) {
      if (value == GcDspTaskProgram.switchAnswer) {
        _waitAnswer = false;
        host.enterLoader();
      } else if (value == GcDspTaskProgram.continueAnswer) {
        _waitAnswer = false;
      }
      return;
    }
    if (_syncLeft > 0) {
      if (_syncLeft == 2) _syncFirst = value;
      if (--_syncLeft == 0) {
        commandWork?.sync(
            host, _syncFirst, value, _passes > 0 ? _pass + 1 : 0);
        if (_passes > 0) _schedule(requestMail);
      }
      return;
    }
    if (_wordsLeft == 0) {
      if (value == GcDspTaskProgram.switchAnswer) {
        host.enterLoader();
        return;
      }
      final low = value.mask16;
      if (low == 0) {
        _syncLeft = 2;
      } else if (low < 0x100) {
        // a count of words; a command has a few words
        _wordsLeft = low;
        _first = -1;
        _words.clear();
      }
      return;
    }
    if (_first < 0) _first = value;
    _words.add(value);
    if (--_wordsLeft > 0) return;
    commandWork?.command(host, _words);
    if (_first >>> 24 == passCommand) {
      _passes = (_first >>> 16).mask8;
      _pass = 0;
      if (_passes == 0) _schedule(switchPointMail);
    } else {
      _schedule(requestMail);
    }
  }

  @override
  void tick(int cpuClocks) {
    final sent = _pending;
    super.tick(cpuClocks);
    if (sent == 0 || _pending != 0) return;
    if (sent == switchPointMail) {
      _waitAnswer = true;
    } else if (sent == requestMail && _passes > 0) {
      host.send(replyHigh << 16 | 0xff00 | ++_pass);
      if (_pass == _passes) {
        _passes = 0;
        _schedule(switchPointMail);
      }
    } else if (sent == requestMail) {
      host.send(replyHigh << 16 | _first >>> 16);
    }
  }

  @override
  void save(StateWriter s) {
    super.save(s);
    // The work's fields follow; states without them have six fields.
    s.ints([
      _wordsLeft,
      _first,
      _syncLeft,
      _passes,
      _pass,
      _waitAnswer ? 1 : 0,
      _syncFirst,
      _words.length,
      ..._words,
      ...?commandWork?.fields,
    ]);
  }

  @override
  void load(StateReader s) {
    super.load(s);
    final f = s.ints();
    if (f.length < 6) throw StateMismatch('gc-dsp-command state layout');
    _wordsLeft = f[0];
    _first = f[1];
    _syncLeft = f[2];
    _passes = f[3];
    _pass = f[4];
    _waitAnswer = f[5] != 0;
    _words.clear();
    if (f.length > 6) {
      // the first sync mail, the command words and the work's fields
      _syncFirst = f[6];
      final count = f[7];
      _words.addAll(f.sublist(8, 8 + count));
      commandWork?.fields = f.sublist(8 + count);
    }
  }
}
