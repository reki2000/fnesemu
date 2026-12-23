import 'dart:typed_data';

import '../../benchmark_metrics.dart';
import '../../field_output.dart' show FieldProducer, createFieldOutput;
import '../../state.dart';
import '../../types.dart';
import '../../util/int.dart';
import '../../util/uint32list.dart';
import '../../util/wasm.dart';
import 'fault.dart';
import 'gpu_palette.dart';
import 'gpu_render.dart';
import 'gpu_yuv.dart';
import 'spg.dart';
import 'ta.dart';
import 'vram_pages.dart';

/// GPU texture memory addressing and functional framebuffer readout.
/// SPG supplies field timing; TA and CORE share the physical VRAM display lists.
class DcGpu {
  /// [video] is the output of the interlaced fields, or a new one.
  DcGpu({FieldProducer? video}) : _fields = video ?? createFieldOutput().producer {
    spg.onFieldEnd = _finishField;
    spg.onScanPosition = _scanLine;
  }
  final spg = DcSpg();
  void Function(int)? onNormal, onError;
  late final ta = DcTa(vram,
      onNormal: (sources) => onNormal?.call(sources),
      onError: (sources) => onError?.call(sources));
  late final yuv =
      DcGpuYuv(vram, onNormal: (sources) => onNormal?.call(sources));
  final palette = DcGpuPalette();
  final _memoryTiming = Uint32List.fromList([0x20, 0, 0x15f28997, 0x90639]);
  late final render =
      DcGpuRender(vram, palette, onNormal: (sources) => onNormal?.call(sources))
        ..reset()
        ..displayReadControl = () => _readControl;

  void _saveComponents(StateWriter writer) {
    spg.saveState(writer);
    palette.saveState(writer);
    yuv.saveState(writer);
    ta.saveState(writer);
    render.saveState(writer);
  }

  void _loadComponents(StateReader reader) {
    spg.loadState(reader);
    palette.loadState(reader);
    yuv.loadState(reader);
    ta.loadState(reader);
    render.loadState(reader);
  }

  void _saveImage(StateWriter writer, ImageBuffer image) {
    writer.ints([
      image.width,
      image.height,
      image.displayWidth,
      image.displayHeight ?? -1
    ]);
    writer.ints(image.buffer);
  }

  ImageBuffer _loadImage(StateReader reader) {
    final dimensions = reader.ints(), pixels = reader.ints();
    if (dimensions.length != 4 ||
        dimensions[0] < 0 ||
        dimensions[0] > 2048 ||
        dimensions[1] < 0 ||
        dimensions[1] > 4096 ||
        dimensions[2] < 0 ||
        dimensions[2] > 4096 ||
        dimensions[3] < -1 ||
        dimensions[3] > 4096 ||
        dimensions[0] * dimensions[1] != pixels.length ||
        pixels.any((pixel) => pixel < 0 || pixel > 0xffffffff)) {
      throw const StateMismatch('GPU scanout image state');
    }
    return ImageBuffer(
        dimensions[0], dimensions[1], Uint32List.fromList(pixels),
        displayWidth_: dimensions[2],
        displayHeight: dimensions[3] < 0 ? null : dimensions[3]);
  }

  int _vblankEpoch = 0, _deferredEpoch = -1;
  bool _scanSkipped = false;

  /// Whether the core must stop for [render.computeWait] before continuing:
  /// a CPU/DMA reader or the next render wants the deferred tiles,
  /// strip-buffer mode is active, a full frame has passed since the render
  /// completed, or the scanout has reached its last row while it holds rows.
  bool get waitsForCompute {
    if (!render.deferred || render.computeWait == null) {
      _deferredEpoch = -1;
      if (_heldRows.isNotEmpty) _convertHeldRows();
      return false;
    }
    if (render.waitRequested) return true;
    if (_stripLines != 0) return !render.busy;
    if (render.busy) return false;
    if (_deferredEpoch < 0) _deferredEpoch = _vblankEpoch;
    if (_vblankEpoch - _deferredEpoch >= 2) return true;
    if (!_heldLastRow) return false;
    render.keepHolding();
    return true;
  }

  // The visible rows of the scan under way that read tiles whose results have
  // not come: the row, its VRAM address, and whether the line began blanked.
  final _heldRows = <(int, int, bool)>[];
  bool _heldLastRow = false;

  void _dropHeldRows() {
    _heldRows.clear();
    _heldLastRow = false;
  }

  void _convertHeldRows() {
    final frame = _scanning;
    if (frame != null) {
      render.flushTiles();
      for (final (row, start, lineBlank) in _heldRows) {
        _convertRow(frame, row, start, false, lineBlank);
      }
    }
    _dropHeldRows();
  }

  void saveState(StateWriter writer) {
    render.flushTiles();
    if (_heldRows.isNotEmpty && render.computeWait == null) _convertHeldRows();
    render.startQueued();
    writer.section('dc.gpu');
    writer.bytes(vram);
    writer.bytes(_linearModes);
    writer.ints([
      _reset,
      _border,
      _readControl,
      _sof1,
      _sof2,
      _size,
      _videoControl,
      _scanStartY,
      _startY,
      _activeSof1,
      _activeSof2,
      ..._memoryTiming
    ]);
    _saveImage(writer, _fields.picture ?? _blank);
    writer.boolean(_scanning != null);
    if (_scanning != null) _saveImage(writer, _completeScan(_scanning!));
    _saveComponents(writer);
  }

  void _readState(StateReader reader) {
    reader.section('dc.gpu');
    final memory = reader.bytes(), modes = reader.bytes(), v = reader.ints();
    final presented = _loadImage(reader);
    final scanning = reader.boolean() ? _loadImage(reader) : null;
    if (memory.length != vramSize ||
        modes.length != 2 ||
        modes.any((value) => value > 1) ||
        v.length != 15 ||
        v.any((value) => value < 0) ||
        v[0] > 7 ||
        v[1] & ~0x1ffffff != 0 ||
        v[2] & ~0xffff7f != 0 ||
        (v[2].bit22 &&
            (v[2] & 0x3f0000 == 0 || v[2].bit16)) ||
        v[3] & ~0xfffffc != 0 ||
        v[4] & ~0xfffffc != 0 ||
        v[5] & ~0x3fffffff != 0 ||
        v[6] & ~0x3f01ff != 0 ||
        v[6] & 0xf0 > 0x30 ||
        v[7] > 1023 ||
        v[8] & ~0x03ff03ff != 0 ||
        v[9] & ~0xfffffc != 0 ||
        v[10] & ~0xfffffc != 0 ||
        v[11] & ~255 != 0 ||
        v[12] & ~0x3fffff != 0 ||
        v[13] & ~0x1fffffff != 0 ||
        v[14] & ~0xf7f3f != 0) {
      throw const StateMismatch('GPU memory or scanout controls');
    }
    _loadComponents(reader);
    vram.setAll(0, memory);
    DcVramPages.of(vram).markAll();
    _linearModes.setAll(0, modes);
    _reset = v[0];
    _border = v[1];
    _readControl = v[2];
    _sof1 = v[3];
    _sof2 = v[4];
    _size = v[5];
    _videoControl = v[6];
    _scanStartY = v[7];
    _startY = v[8];
    _activeSof1 = v[9];
    _activeSof2 = v[10];
    _memoryTiming.setAll(0, v.sublist(11));
    _fields.publishPicture(presented);
    _scanning = scanning;
    _scanStaged = false;
    _scanFilled = 1 << 30;
  }

  void loadState(StateReader reader) {
    // Validate the complete graph without advancing any destination device.
    final staged = DcGpu().._readState(reader);
    final writer = StateWriter('dc.gpu.transfer', 1, 0);
    staged._saveComponents(writer);
    final components = StateReader(writer.take(), 'dc.gpu.transfer', 1, 0);
    _loadComponents(components);
    components.end();
    vram.setAll(0, staged.vram);
    DcVramPages.of(vram).markAll();
    _linearModes.setAll(0, staged._linearModes);
    _memoryTiming.setAll(0, staged._memoryTiming);
    _reset = staged._reset;
    _border = staged._border;
    _readControl = staged._readControl;
    _sof1 = staged._sof1;
    _sof2 = staged._sof2;
    _size = staged._size;
    _videoControl = staged._videoControl;
    _scanStartY = staged._scanStartY;
    _startY = staged._startY;
    _activeSof1 = staged._activeSof1;
    _activeSof2 = staged._activeSof2;
    _fieldPresented = false;
    _fields.reset();
    _fields.publishPicture(staged._fields.picture ?? _blank);
    _scanStaged = false;
    _scanning = staged._scanning;
    // A scan that was skipped when the state was taken resumes as any other
    // scan: it ends with the rows that the state holds. Nothing of the skip
    // is kept, whether the GPU was skipping before the load or not.
    _scanSkipped = false;
    _dropHeldRows();
    _spareIsLatest = false;
    _scanSource = null;
    _scanSourceLatest = false;
    _scanFilled = staged._scanFilled;
    _scanBorder = staged._scanBorder;
    _spareBuffer = null;
  }

  static bool polygonFifo(int address) {
    address &= 0xffffffff;
    if (address >= 0xc0000000) return false;
    final physical = address & 0x1dffffff;
    return physical >= 0x10000000 && physical < 0x10800000;
  }

  static bool yuvFifo(int address) {
    address &= 0xffffffff;
    if (address >= 0xc0000000) return false;
    final physical = address & 0x1dffffff;
    return physical >= 0x10800000 && physical < 0x11000000;
  }

  void writeYuv(Uint8List bytes) {
    if (_reset & 5 != 0) {
      throw const DcUnsupported('TA or SDRAM interface is held in reset');
    }
    yuv.accept(bytes);
  }

  final _linearModes = Uint8List(2);

  static bool textureFifo(int address) {
    address &= 0xffffffff;
    if (address >= 0xc0000000) return false;
    final physical = address & 0x1fffffff;
    return (physical >= 0x11000000 && physical < 0x12000000) ||
        (physical >= 0x13000000 && physical < 0x14000000);
  }

  int readFifoRegister(int offset, int size) {
    if (size != 4 || offset & 3 != 0) {
      throw const DcUnsupported(
          'TA interface registers require aligned longwords');
    }
    return offset == 0x80 ? 8 : _linearModes[(offset - 0x84) ~/ 4];
  }

  void writeFifoRegister(int offset, int size, int value) {
    if (size != 4 || offset & 3 != 0) {
      throw const DcUnsupported(
          'TA interface registers require aligned longwords');
    }
    if (offset != 0x80) _linearModes[(offset - 0x84) ~/ 4] = value.mask1;
  }

  void writeTexture(int address, Uint8List bytes) {
    if (!textureFifo(address) || bytes.length != 32 || address & 31 != 0) {
      throw const DcUnsupported(
          'Direct Texture Path requires an aligned 32-byte burst');
    }
    if (_reset & 5 != 0) {
      throw const DcUnsupported('TA or SDRAM interface is held in reset');
    }
    final select = (address >> 25).mask1;
    final aperture = _linearModes[select] != 0 ? 0x05000000 : 0x04000000;
    writeMemory(aperture | (address & 0x7fffff), bytes);
  }

  void writePolygon(Uint8List bytes) {
    if (_reset & 5 != 0) {
      throw const DcUnsupported('TA or SDRAM interface is held in reset');
    }
    ta.accept(bytes);
  }

  static final _blank = ImageBuffer.empty();
  ImageBuffer? _scanning;

  // The fields of an interlaced scanout are kept by [_fields]: a scan that
  // starts while the output is interlaced converts straight into its staging
  // plane ([_scanStaged]). The presented picture is the one of [_fields]
  // whatever it is made of; [_fieldPresented] says that it is made of fields.
  final FieldProducer _fields;

  // the picture of a read of the frame buffer by the host while the display
  // does not run, apart from the timed presentation of [_fields]
  final FieldProducer _capture = createFieldOutput().producer;
  bool _fieldPresented = false, _scanStaged = false;

  // The buffer that the scan after a field takes in the earlier versions is
  // the buffer of that field: [_spareIsLatest] says it is the latest field of
  // [_fields], which is not copied until a scan needs it. [_scanSource] is
  // what the scan under way would have started from, and [_scanSourceLatest]
  // says that it is the latest field of [_fields].
  bool _spareIsLatest = false, _scanSourceLatest = false;
  Uint32List? _scanSource;

  /// The rows of [_scanning] below [_scanFilled] hold their pixels; the
  /// others still take [_scanBorder], the border when it was created.
  int _scanFilled = 0, _scanBorder = 0;
  final _scanEdges = Int32List(5);

  /// Continues from the picture that is not held by [_fields] (one that a
  /// state held, or a progressive one) when it is a weave of the shape of
  /// [field], as the rows of the other parity.
  void _adoptPresented(ImageBuffer field) {
    if (_fieldPresented) return;
    final shown = _fields.picture;
    if (shown != null &&
        shown.width == field.width &&
        shown.height == field.height * 2 &&
        shown.displayWidth == field.displayWidth &&
        shown.displayHeight == (field.displayHeight ?? field.height)) {
      _fields.loadWoven(shown);
    }
  }

  /// The rows of a skipped scan that were not written hold the pixels of the
  /// buffer that took the scan before, so that a state taken now keeps them:
  /// the latest field, a progressive picture, or zeros. [_scanSource] is that
  /// buffer, and the staging plane that holds the scan is not it.
  void _keepSkippedRows(ImageBuffer frame, int row) {
    final from = row * frame.width, source = _scanSource;
    if (_scanSourceLatest) {
      if (!_fields.carryOverRows(row)) {
        frame.buffer.fillRange(from, frame.buffer.length, 0);
      }
    } else if (source == null) {
      frame.buffer.fillRange(from, frame.buffer.length, 0);
    } else {
      frame.buffer.setRange(from, frame.buffer.length, source, from);
    }
  }

  /// A field buffer that no image refers to any more, for the next field.
  Uint32List? _spareBuffer;
  int _scanStartY = 0;
  int _startY = 0x00150015;
  int _activeSof1 = 0, _activeSof2 = 0;
  ImageBuffer get presentedImage => _fields.picture ?? _blank;

  void _finishField(bool field2) {
    final metrics = RenderMetrics.active;
    if (metrics == null) return _presentField(field2);
    return metrics.measure('scanout', () => _presentField(field2));
  }

  void _presentField(bool field2) {
    if (_heldRows.isNotEmpty) {
      if (render.computeWait == null) {
        _convertHeldRows();
      } else {
        _scanSkipped = true;
        _dropHeldRows();
      }
    }
    RenderMetrics.active?.count(_scanSkipped ? 'repeatedFields' : 'presentedFields');
    if (_scanSkipped) {
      _scanSkipped = false;
      _scanning = null;
      _scanStaged = false;
      _fields.discardField();
      _activeSof1 = _sof1;
      _activeSof2 = _sof2;
      _vblankEpoch++;
      return;
    }
    final scanning = _scanning;
    final field =
        scanning == null ? ImageBuffer.empty() : _completeScan(scanning);
    final staged = _scanStaged;
    _scanning = null;
    _scanStaged = false;
    _scanSource = null;
    _scanSourceLatest = false;
    if (staged && spg.interlaced && field.buffer.isNotEmpty) {
      // the field is in the staging plane already
      _adoptPresented(field);
      _fields.commitField(field2 ? 1 : 0);
      _fieldPresented = true;
      _spareIsLatest = true;
    } else if (!spg.interlaced || field.buffer.isEmpty) {
      final previous = _fields.picture?.buffer ?? _blank.buffer;
      _fieldPresented = false;
      // a field of the staging plane is kept by the picture, as a copy
      // (and its plane is not committed, whatever the output holds)
      _fields.publishPicture(staged && field.buffer.isNotEmpty
          ? ImageBuffer(field.width, field.height,
              Uint32List.fromList(field.buffer),
              displayWidth_: field.displayWidth,
              displayHeight: field.displayHeight)
          : field);
      // The image before last is no longer presented; its buffer takes the
      // next field.
      _spareIsLatest = false;
      if (previous.isNotEmpty && !identical(previous, field.buffer)) {
        _spareBuffer = previous;
      }
    } else {
      // a scan that began before the output was interlaced
      _adoptPresented(field);
      _fields.writeField(field, field2 ? 1 : 0);
      _fieldPresented = true;
      _spareBuffer = field.buffer;
    }
    _activeSof1 = _sof1;
    _activeSof2 = _sof2;
    _vblankEpoch++;
  }

  static const vramSize = 0x800000;
  final vram = Uint8List(vramSize);
  late final _vram16 = Uint16List.view(vram.buffer);
  int _reset = 7, _border = 0, _readControl = 0;
  int _sof1 = 0, _sof2 = 0, _size = 0, _videoControl = 0x108;

  /// Storage uses the 32-bit aperture's two contiguous 4 MiB banks.
  @pragma('vm:prefer-inline')
  static int? vramOffset(int address) {
    address = address.mask32;
    if (address >= 0xc0000000) return null;
    final physical = address & 0x1dffffff;
    if (physical >= 0x05000000 && physical < 0x06000000) {
      return physical & 0x7fffff;
    }
    if (physical >= 0x04000000 && physical < 0x05000000) {
      final offset = physical & 0x7fffff;
      return (offset.mask2) | ((offset >> 1) & 0x3ffffc) | ((offset & 4) << 20);
    }
    return null;
  }

  void validateTransfer(int size) {
    // Eight-byte SH4 transfers are two consecutive longword bus accesses.
    if (![2, 4, 8, 32].contains(size)) {
      throw DcUnsupported('GPU VRAM bus requires word/longword/burst access');
    }
  }

  Uint8List readMemory(int address, int size, {bool peek = false}) {
    if (!peek) validateTransfer(size);
    if (render.deferred) {
      for (var i = 0; i < size; i++) {
        final offset = vramOffset(address + i)!;
        render.touch(offset, offset + 1);
      }
    }
    return Uint8List.fromList(
        [for (var i = 0; i < size; i++) vram[vramOffset(address + i)!]]);
  }

  void writeMemory(int address, Uint8List values) {
    validateTransfer(values.length);
    final pages = DcVramPages.of(vram);
    for (var i = 0; i < values.length; i++) {
      final offset = vramOffset(address + i)!;
      pages.mark(offset);
      vram[offset] = values[i];
    }
  }

  void reset({bool clearMemory = false}) {
    spg.reset();
    _linearModes.fillRange(0, 2, 0);
    palette.reset(clearMemory: clearMemory);
    ta.reset();
    yuv.reset();
    render.reset();
    _fieldPresented = false;
    _fields.reset();
    _scanStaged = false;
    _scanSkipped = false;
    _dropHeldRows();
    _spareIsLatest = false;
    _scanSource = null;
    _scanSourceLatest = false;
    _scanning = null;
    _spareBuffer = null;
    _scanStartY = 0;
    _startY = 0x00150015;
    _activeSof1 = _activeSof2 = 0;
    _reset = 7;
    _border = _readControl = _sof1 = _sof2 = _size = 0;
    _videoControl = 0x108;
    _memoryTiming.setAll(0, [0x20, 0, 0x15f28997, 0x90639]);
    if (clearMemory) {
      vram.fillRange(0, vramSize, 0);
      DcVramPages.of(vram).markAll();
    }
  }

  int read(int offset, int size) {
    if (size != 4) {
      // Byte and word reads return the addressed lanes of the longword.
      if ((size != 1 && size != 2) || offset & (size - 1) != 0) {
        throw DcUnsupported('GPU registers require aligned access');
      }
      final shift = (offset.mask2) * 8;
      return (read(offset & ~3, 4) >>> shift) & ((1 << (size * 8)) - 1);
    }
    if (_spgRegister(offset)) {
      return spg.read(offset);
    }
    if (offset >= 0x1000 && offset < 0x2000) {
      return palette.read(offset - 0x1000, size);
    }
    if (offset == 0x108) return palette.control;
    if (offset == 0x110) return _memoryTiming[3];
    if (const [0xa0, 0xa4, 0xa8].contains(offset)) {
      return _memoryTiming.getUint32LE(offset - 0xa0);
    }
    if (const [0x148, 0x14c, 0x150].contains(offset)) return yuv.read(offset);
    if (_taRegister(offset)) return ta.read(offset);
    if (DcGpuRender.handles(offset)) return render.read(offset);
    return switch (offset) {
      0 => 0x17fd11db,
      4 => 0x11,
      8 => _reset,
      0x40 => _border,
      0x44 => _readControl,
      0x50 => _sof1,
      0x54 => _sof2,
      0x5c => _size,
      0xe8 => _videoControl,
      0xec => spg.displayX,
      0xf0 => _startY,
      0x114 => _selectSecond(spg.field2) ? _activeSof2 : _activeSof1,
      _ => throw DcUnsupported('unimplemented GPU register: $offset'),
    };
  }

  void write(int offset, int size, int value) {
    if (size == 4 && offset == 0x110) {
      _memoryTiming[3] = value & 0xf7f3f;
      return;
    }
    if (size != 4) {
      throw DcUnsupported('GPU registers require longword access');
    }
    if (const [0xa0, 0xa4, 0xa8].contains(offset)) {
      final index = (offset - 0xa0) ~/ 4;
      _memoryTiming[index] = value & const [0xff, 0x3fffff, 0x1fffffff][index];
      return;
    }
    if (_spgRegister(offset)) {
      return spg.write(offset, value);
    }
    if (offset >= 0x1000 && offset < 0x2000) {
      return palette.write(offset - 0x1000, size, value);
    }
    if (offset == 0x108) {
      palette.control = value;
      return;
    }
    if (const [0x148, 0x14c, 0x150].contains(offset)) {
      return yuv.write(offset, value);
    }
    if (_taRegister(offset)) return ta.write(offset, value);
    if (DcGpuRender.handles(offset)) {
      if (offset == 0x14 && _reset & 6 != 0) {
        throw const DcUnsupported('CORE or SDRAM interface is held in reset');
      }
      return render.write(offset, value);
    }
    switch (offset) {
      case 0:
      case 4:
      case 0x114:
        return;
      case 8:
        _reset = value.mask3;
        if (value.bit0) {
          ta.reset(registers: false);
          yuv.reset();
        }
        if (value.bit1) render.reset(registers: false);
      case 0x40:
        _border = value & 0x1ffffff;
      case 0x44:
        if ((render.busy || render.stripWatching) &&
            (value ^ _readControl) & 0x7f0000 != 0) {
          throw const DcUnsupported(
              'GPU strip configuration changed during rendering');
        }
        if (value.bit22 &&
            (value & 0x3f0000 == 0 || value.bit16)) {
          throw const DcUnsupported('GPU invalid strip-buffer size');
        }
        _readControl = value & 0xffff7f;
        spg.setFastClock(value.bit23);
      case 0x50:
        _sof1 = value & 0xfffffc;
      case 0x54:
        _sof2 = value & 0xfffffc;
      case 0x5c:
        _size = value & 0x3fffffff;
      case 0xe8:
        if (value & 0xf0 > 0x30) {
          throw DcUnsupported('GPU external field modes are unimplemented');
        }
        _videoControl = value & 0x3f01ff;
      case 0xec:
        spg.displayX = value.mask10;
      case 0xf0:
        _startY = value & 0x03ff03ff;
      default:
        throw DcUnsupported('unimplemented GPU register: $offset');
    }
  }

  static bool _spgRegister(int offset) => switch (offset) {
        0xc4 || 0xc8 || 0xcc || 0xd0 || 0xd4 || 0xd8 || 0xdc || 0xe0 || 0x10c =>
          true,
        _ => false,
      };

  bool _taRegister(int offset) => const [
        0x124,
        0x128,
        0x12c,
        0x130,
        0x134,
        0x138,
        0x13c,
        0x140,
        0x144,
        0x160,
        0x164
      ].contains(offset);

  bool _selectSecond(bool field2) => switch ((_videoControl >> 4).mask4) {
        1 => !field2,
        2 => false,
        3 => true,
        _ => field2
      };

  @pragma('vm:unsafe:no-bounds-checks')
  void _scanLine(int line, bool field2) {
    final metrics = RenderMetrics.active;
    if (metrics == null) return _scanRow(line, field2);
    return metrics.measure('scanout', () => _scanRow(line, field2));
  }

  void _scanRow(int line, bool field2) {
    if (!_readControl.bit0 && _scanning == null) return;
    final second = _selectSecond(field2);
    final firstLine = (second ? _startY >> 16 : _startY).mask10;
    final delta = line - firstLine;
    if (delta < 0 && _scanning == null) return;
    final targetDelta = line - (_scanning == null ? firstLine : _scanStartY);
    if (targetDelta < 0 || (spg.interlaced && targetDelta.isOdd)) return;
    final row = targetDelta ~/ (spg.interlaced ? 2 : 1);
    final sourceLine = delta ~/ (spg.interlaced ? 2 : 1);
    final lineRepeat = _readControl.bit1 ? 2 : 1;
    final sourceRow = sourceLine ~/ lineRepeat;
    final sourceHeight = ((_size >> 10).mask10) + 1;
    if (sourceRow >= sourceHeight && _scanning == null) return;
    final depth = (_readControl >> 2).mask2;
    final bytesPerPixel = depth < 2 ? 2 : depth + 1;
    final words = (_size.mask10) + 1;
    final sourceWidth = words * 4 ~/ bytesPerPixel;
    final stride = (words - 1 + ((_size >> 20).mask10)) * 4;
    final border = _borderColor;
    final pixelRepeat = _videoControl.bit8 ? 2 : 1;
    if (_scanning == null) {
      _scanStartY = firstLine;
      final length = sourceWidth * sourceHeight * lineRepeat;
      var spare = _spareBuffer;
      if (spare != null && spare.length != length) spare = null;
      final latest = spare == null && _spareBuffer == null && _spareIsLatest;
      _spareBuffer = null;
      _spareIsLatest = false;
      // an interlaced field is converted straight into the staging plane
      // (as is a progressive one that keeps the rows of the field before it)
      _scanStaged = spg.interlaced || latest;
      _scanSource = spare;
      _scanSourceLatest = latest;
      _scanning = ImageBuffer(
          sourceWidth,
          sourceHeight * lineRepeat,
          _scanStaged
              ? _fields.beginField(sourceWidth, sourceHeight * lineRepeat,
                  sourceWidth * pixelRepeat, sourceHeight * lineRepeat)
              : spare ?? Uint32List(length),
          displayWidth_: sourceWidth * pixelRepeat,
          displayHeight: sourceHeight * lineRepeat);
      _scanFilled = 0;
      _scanBorder = border;
    }
    final frame = _scanning!;
    if (row >= frame.height) return;
    // The line below writes every column of the row.
    _fillScanRows(frame, row);
    if (_scanFilled <= row) _scanFilled = row + 1;
    final stripLines = _stripLines;
    if (_scanSkipped) return;
    if (stripLines == 0 &&
        !render.holdsScanout &&
        render.deferred &&
        render.computeWait != null &&
        _deferredEpoch >= 0 &&
        _vblankEpoch == _deferredEpoch + 1) {
      // Async GPU render is still in flight; keep the previously presented
      // image for this field so the GPU overlaps with this frame's CPU work.
      _scanSkipped = true;
      if (_scanStaged) _keepSkippedRows(frame, row);
      return;
    }
    final start = stripLines == 0
        ? (second ? _activeSof2 : _activeSof1) + sourceRow * stride
        : render.read((sourceRow ~/ stripLines).isOdd ? 0x64 : 0x60) +
            (sourceRow % stripLines) * stride;
    final blank = !_readControl.bit0 ||
        _videoControl.bit3 ||
        spg.verticalBlank ||
        delta < 0 ||
        sourceRow >= sourceHeight;
    final lineBlank = spg.horizontalBlank;
    if (_heldRows.isNotEmpty && (spg.verticalBlank || row == frame.height - 1)) {
      _heldLastRow = true;
    }
    if (!blank && render.deferred) {
      if (stripLines == 0) {
        final first = start & (vramSize - 1);
        final end = first + sourceWidth * bytesPerPixel;
        if (render.holdsScanout && render.awaits(first, end)) {
          _heldRows.add((row, start, lineBlank));
          if (row == frame.height - 1) _heldLastRow = true;
          return;
        }
        render.touch(first, end);
      } else {
        render.flushTiles();
      }
    }
    if (!blank && stripLines != 0 && !render.stripReady(sourceRow)) {
      render.stripHazard();
      onError?.call(1 << 1);
    }
    _convertRow(frame, row, start, blank, lineBlank);
    if (!blank &&
        stripLines != 0 &&
        sourceLine % lineRepeat == lineRepeat - 1) {
      render.consumeStripRow(sourceRow, last: sourceRow == sourceHeight - 1);
    }
  }

  /// Converts the pixels at the VRAM address [start] into [row] of [frame].
  @pragma('vm:unsafe:no-bounds-checks')
  void _convertRow(
      ImageBuffer frame, int row, int start, bool blank, bool lineBlank) {
    final stripLines = _stripLines;
    final depth = (_readControl >> 2).mask2;
    final bytesPerPixel = depth < 2 ? 2 : depth + 1;
    final sourceWidth = (_size.mask10 + 1) * 4 ~/ bytesPerPixel;
    final concat = (_readControl >> 4).mask3;
    final border = _borderColor;
    final pixelRepeat = _videoControl.bit8 ? 2 : 1;
    final blankStart = spg.hblank.mask10, blankEnd = (spg.hblank >> 16).mask10;
    final buffer = frame.buffer, base = row * frame.width;
    final displayX = spg.displayX, pixelsPerLine = spg.pixelsPerLine;
    // Strip buffers interleave banks; other lines read VRAM directly.
    final direct = stripLines == 0;
    final table = depth < 2 ? _pixelTable(depth, concat) : null;
    const mask = vramSize - 1;
    bool visible(int x) {
      final clock = displayX + x * pixelRepeat;
      var horizontalBlank = lineBlank, latestEdge = -1;
      if (blankStart >= displayX && blankStart <= clock) {
        horizontalBlank = true;
        latestEdge = blankStart;
      }
      if (blankEnd >= displayX && blankEnd <= clock && blankEnd >= latestEdge) {
        horizontalBlank = false;
      }
      return !blank &&
          !horizontalBlank &&
          x < sourceWidth &&
          clock < pixelsPerLine;
    }

    // Visibility changes only where the clock crosses a blanking edge or
    // a line limit, so each span between those columns is filled at once.
    int column(int clock) {
      final x = (clock - displayX + pixelRepeat - 1) ~/ pixelRepeat;
      return x < 0 ? 0 : (x > frame.width ? frame.width : x);
    }

    final edges = _scanEdges;
    edges[0] = column(blankStart);
    edges[1] = column(blankEnd);
    edges[2] = column(pixelsPerLine);
    edges[3] = sourceWidth < frame.width ? sourceWidth : frame.width;
    edges[4] = frame.width;
    for (var i = 1; i < 5; i++) {
      final v = edges[i];
      var j = i - 1;
      while (j >= 0 && edges[j] > v) {
        edges[j + 1] = edges[j];
        j--;
      }
      edges[j + 1] = v;
    }
    var x = 0;
    for (var ei = 0; ei < 5; ei++) {
      final edge = edges[ei];
      if (edge <= x) continue;
      if (!visible(x)) {
        buffer.fill(base + x, base + edge, border);
      } else if (!direct) {
        for (; x < edge; x++) {
          buffer[base + x] = _pixel(start + x * bytesPerPixel, depth, concat);
        }
      } else if (table != null) {
        final first = (start + x * 2) & mask, count = edge - x;
        if (!first.bit0 && first + count * 2 <= vramSize) {
          // Aligned and without wrap: one 16-bit load per pixel.
          final words = _vram16;
          final from = first >> 1, end = from + count, at = base + x - from;
          var i = from;
          if (isDart2Wasm) {
            for (var v = vram; i < end; i++) {
              buffer[at + i] = table[v[i * 2] | v[i * 2 + 1] << 8];
            }
          }
          final end4 = end - 3;
          for (; i < end4; i += 4) {
            buffer[at + i] = table[words[i]];
            buffer[at + i + 1] = table[words[i + 1]];
            buffer[at + i + 2] = table[words[i + 2]];
            buffer[at + i + 3] = table[words[i + 3]];
          }
          for (; i < end; i++) {
            buffer[at + i] = table[words[i]];
          }
          x = edge;
          continue;
        }
        for (var address = start + x * 2; x < edge; x++, address += 2) {
          buffer[base + x] =
              table[vram[address & mask] | (vram[(address + 1) & mask] << 8)];
        }
      } else {
        for (var address = start + x * bytesPerPixel;
            x < edge;
            x++, address += bytesPerPixel) {
          buffer[base + x] = 0xff000000 |
              (vram[address & mask] << 16) |
              (vram[(address + 1) & mask] << 8) |
              vram[(address + 2) & mask];
        }
      }
      x = edge;
    }
  }

  /// Gives the rows of [frame] from [_scanFilled] up to [row] the border.
  void _fillScanRows(ImageBuffer frame, int row) {
    if (_scanFilled >= row) return;
    frame.buffer
        .fill(_scanFilled * frame.width, row * frame.width, _scanBorder);
    _scanFilled = row;
  }

  ImageBuffer _completeScan(ImageBuffer frame) {
    _fillScanRows(frame, frame.height);
    return frame;
  }

  int get _stripLines =>
      !_readControl.bit22 ? 0 : ((_readControl >> 17).mask5) * 32;

  int? get clocksToStripScan =>
      _stripLines == 0 ? null : spg.clocksToScanPosition;

  int get _borderColor =>
      _color((_border >> 16).mask8, (_border >> 8).mask8, _border.mask8);

  Uint32List? _table;
  int _tableKey = -1;

  /// Colors of every 16-bit pixel for one depth and concatenation value.
  Uint32List _pixelTable(int depth, int concat) {
    final key = depth << 3 | concat;
    if (key == _tableKey) return _table!;
    final table = _table ??= Uint32List(0x10000);
    for (var value = 0; value < 0x10000; value++) {
      table[value] = _color16(value, depth, concat);
    }
    _tableKey = key;
    return table;
  }

  int _color16(int value, int depth, int concat) {
    final red = (((value >> (depth == 0 ? 10 : 11)).mask5) << 3) | concat;
    final green = depth == 0
        ? (((value >> 5).mask5) << 3) | concat
        : (((value >> 5).mask6) << 2) | (concat.mask2);
    final blue = ((value.mask5) << 3) | concat;
    return _color(red, green, blue);
  }

  int _pixel(int address, int depth, int concat) {
    if (depth >= 2) {
      return _color(_byte(address + 2), _byte(address + 1), _byte(address));
    }
    return _color16(_byte(address) | (_byte(address + 1) << 8), depth, concat);
  }

  int _byte(int address) {
    if (_stripLines != 0 && address.bit24) {
      address =
          (address.mask2) | ((address >> 1) & 0x3ffffc) | ((address & 4) << 20);
    }
    return vram[address & (vramSize - 1)];
  }

  int _color(int red, int green, int blue) =>
      (0xff000000 | (blue << 16) | (green << 8) | red).mask32;

  /// Captures framebuffer data, not a raster-timed or border-positioned CRT image.
  ImageBuffer image({bool field2 = false}) => _image(field2: field2);

  ImageBuffer _image({bool field2 = false}) {
    if (!_readControl.bit0) {
      _capture.publishPicture(_blank);
      return _capture.picture!;
    }
    final depth = (_readControl >> 2).mask2;
    final bytesPerPixel = depth < 2 ? 2 : depth + 1;
    final words = (_size.mask10) + 1;
    final width = words * 4 ~/ bytesPerPixel;
    final height = ((_size >> 10).mask10) + 1;
    final stride = (words - 1 + ((_size >> 20).mask10)) * 4;
    final second = _selectSecond(field2);
    final start = second ? _sof2 : _sof1;
    final concat = (_readControl >> 4).mask3;
    final pixels = _capture.beginPicture(
        width,
        height,
        width * (_videoControl.bit8 ? 2 : 1),
        height * (_readControl.bit1 ? 2 : 1));
    final blank = _videoControl.bit3;
    final border =
        _color((_border >> 16).mask8, (_border >> 8).mask8, _border.mask8);
    for (var y = 0; y < height; y++) {
      final stripLines = _stripLines;
      final rowStart = stripLines == 0
          ? start + y * stride
          : render.read((y ~/ stripLines).isOdd ? 0x64 : 0x60) +
              (y % stripLines) * stride;
      for (var x = 0; x < width; x++) {
        final address = rowStart + x * bytesPerPixel;
        pixels[y * width + x] = blank ? border : _pixel(address, depth, concat);
      }
    }
    _capture.commitPicture();
    return _capture.picture!;
  }
}
