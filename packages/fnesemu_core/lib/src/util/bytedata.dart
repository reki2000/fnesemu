import 'dart:typed_data';

extension ByteDataEx on ByteData {
  @pragma('vm:prefer-inline')
  int getUint16LE(int byteOffset) => getUint16(byteOffset, Endian.little);
  @pragma('vm:prefer-inline')
  int getUint16BE(int byteOffset) => getUint16(byteOffset, Endian.big);

  @pragma('vm:prefer-inline')
  int getUint32LE(int byteOffset) => getUint32(byteOffset, Endian.little);
  @pragma('vm:prefer-inline')
  int getUint32BE(int byteOffset) => getUint32(byteOffset, Endian.big);

  @pragma('vm:prefer-inline')
  int getUint64LE(int byteOffset) => getUint64(byteOffset, Endian.little);
  @pragma('vm:prefer-inline')
  int getUint64BE(int byteOffset) => getUint64(byteOffset, Endian.big);

  @pragma('vm:prefer-inline')
  int getInt16LE(int byteOffset) => getInt16(byteOffset, Endian.little);
  @pragma('vm:prefer-inline')
  int getInt16BE(int byteOffset) => getInt16(byteOffset, Endian.big);

  @pragma('vm:prefer-inline')
  int getInt32LE(int byteOffset) => getInt32(byteOffset, Endian.little);
  @pragma('vm:prefer-inline')
  int getInt32BE(int byteOffset) => getInt32(byteOffset, Endian.big);

  @pragma('vm:prefer-inline')
  int getInt64LE(int byteOffset) => getInt64(byteOffset, Endian.little);
  @pragma('vm:prefer-inline')
  int getInt64BE(int byteOffset) => getInt64(byteOffset, Endian.big);

  @pragma('vm:prefer-inline')
  double getFloat32LE(int byteOffset) => getFloat32(byteOffset, Endian.little);
  @pragma('vm:prefer-inline')
  double getFloat32BE(int byteOffset) => getFloat32(byteOffset, Endian.big);

  @pragma('vm:prefer-inline')
  double getFloat64LE(int byteOffset) => getFloat64(byteOffset, Endian.little);
  @pragma('vm:prefer-inline')
  double getFloat64BE(int byteOffset) => getFloat64(byteOffset, Endian.big);

  @pragma('vm:prefer-inline')
  void setUint16LE(int byteOffset, int value) =>
      setUint16(byteOffset, value, Endian.little);
  @pragma('vm:prefer-inline')
  void setUint16BE(int byteOffset, int value) =>
      setUint16(byteOffset, value, Endian.big);

  @pragma('vm:prefer-inline')
  void setUint32LE(int byteOffset, int value) =>
      setUint32(byteOffset, value, Endian.little);
  @pragma('vm:prefer-inline')
  void setUint32BE(int byteOffset, int value) =>
      setUint32(byteOffset, value, Endian.big);

  @pragma('vm:prefer-inline')
  void setUint64LE(int byteOffset, int value) =>
      setUint64(byteOffset, value, Endian.little);
  @pragma('vm:prefer-inline')
  void setUint64BE(int byteOffset, int value) =>
      setUint64(byteOffset, value, Endian.big);

  @pragma('vm:prefer-inline')
  void setInt16LE(int byteOffset, int value) =>
      setInt16(byteOffset, value, Endian.little);
  @pragma('vm:prefer-inline')
  void setInt16BE(int byteOffset, int value) =>
      setInt16(byteOffset, value, Endian.big);

  @pragma('vm:prefer-inline')
  void setInt32LE(int byteOffset, int value) =>
      setInt32(byteOffset, value, Endian.little);
  @pragma('vm:prefer-inline')
  void setInt32BE(int byteOffset, int value) =>
      setInt32(byteOffset, value, Endian.big);

  @pragma('vm:prefer-inline')
  void setInt64LE(int byteOffset, int value) =>
      setInt64(byteOffset, value, Endian.little);
  @pragma('vm:prefer-inline')
  void setInt64BE(int byteOffset, int value) =>
      setInt64(byteOffset, value, Endian.big);

  @pragma('vm:prefer-inline')
  void setFloat32LE(int byteOffset, double value) =>
      setFloat32(byteOffset, value, Endian.little);
  @pragma('vm:prefer-inline')
  void setFloat32BE(int byteOffset, double value) =>
      setFloat32(byteOffset, value, Endian.big);

  @pragma('vm:prefer-inline')
  void setFloat64LE(int byteOffset, double value) =>
      setFloat64(byteOffset, value, Endian.little);
  @pragma('vm:prefer-inline')
  void setFloat64BE(int byteOffset, double value) =>
      setFloat64(byteOffset, value, Endian.big);
}
