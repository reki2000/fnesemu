import '../../../util/state.dart';
import 'dsp.dart';

/// The task protocol of a DSP microcode, without its audio processing.
///
/// A task that the boot ROM starts announces itself to the CPU with a mail
/// whose high half is 0xDCD1 and raises DSPINT. The microcode does this
/// with stores to the mailbox and interrupt registers of the DSP (DMBH,
/// DMBL, DIRQ), which can be read in the uploaded code: 0xDCD10000 after
/// the init vector, 0xDCD10001 after the resume vector and 0xDCD10002 when
/// it yields. The CPU side of the task manager calls the init callback of
/// the task on 0xDCD10000 and waits for it.
///
/// Only the start is modelled: the program sends 0xDCD10000 once a short
/// delay after the start, an assumed value. The mails the CPU sends after
/// that are recorded and not answered.
class GcDspTaskProgram extends GcDspProgram {
  static const initMail = 0xdcd10000;

  /// CPU clocks from the start of the task to its first mail (assumed).
  static const startClocks = 20000;

  int _untilStart = startClocks;

  /// The mails from the CPU, for the debugger.
  final mails = <int>[];

  @override
  void mail(int value) {
    if (mails.length >= 1024) mails.removeAt(0);
    mails.add(value);
  }

  @override
  void tick(int cpuClocks) {
    if (_untilStart <= 0) return;
    _untilStart -= cpuClocks;
    if (_untilStart > 0) return;
    host.send(initMail);
    host.raiseDspInt();
  }

  @override
  void save(StateWriter s) {
    s.int32(_untilStart);
    s.ints(mails);
  }

  @override
  void load(StateReader s) {
    _untilStart = s.int32();
    mails
      ..clear()
      ..addAll(s.ints());
  }
}
