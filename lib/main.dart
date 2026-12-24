import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

void main() {
  runApp(const ContactAngleApp());
}

class ContactAngleApp extends StatelessWidget {
  const ContactAngleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'قياس زاوية التماس',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      home: const ContactAngleScreen(),
    );
  }
}

enum WorkflowMode { fullAuto, fullManual }
enum BaselineMode { autoMaxWidth, manual }
enum EditMode { viewZoom, baseline, leftContact, rightContact }

class ContactAngleResult {
  final double leftAngleDeg;
  final double rightAngleDeg;
  final double meanAngleDeg;
  final double areaPx2;
  final double ellipseAreaPx2;
  final double errorPercent;
  final Offset center;
  final double rx;
  final double ry;
  final double rotationRad;
  final Offset leftContact;
  final Offset rightContact;
  final List<Offset> edgePoints;

  const ContactAngleResult({
    required this.leftAngleDeg,
    required this.rightAngleDeg,
    required this.meanAngleDeg,
    required this.areaPx2,
    required this.ellipseAreaPx2,
    required this.errorPercent,
    required this.center,
    required this.rx,
    required this.ry,
    required this.rotationRad,
    required this.leftContact,
    required this.rightContact,
    required this.edgePoints,
  });

  ContactAngleResult copyWith({
    double? leftAngleDeg,
    double? rightAngleDeg,
    double? meanAngleDeg,
    double? areaPx2,
    double? ellipseAreaPx2,
    double? errorPercent,
    Offset? center,
    double? rx,
    double? ry,
    double? rotationRad,
    Offset? leftContact,
    Offset? rightContact,
    List<Offset>? edgePoints,
  }) {
    return ContactAngleResult(
      leftAngleDeg: leftAngleDeg ?? this.leftAngleDeg,
      rightAngleDeg: rightAngleDeg ?? this.rightAngleDeg,
      meanAngleDeg: meanAngleDeg ?? this.meanAngleDeg,
      areaPx2: areaPx2 ?? this.areaPx2,
      ellipseAreaPx2: ellipseAreaPx2 ?? this.ellipseAreaPx2,
      errorPercent: errorPercent ?? this.errorPercent,
      center: center ?? this.center,
      rx: rx ?? this.rx,
      ry: ry ?? this.ry,
      rotationRad: rotationRad ?? this.rotationRad,
      leftContact: leftContact ?? this.leftContact,
      rightContact: rightContact ?? this.rightContact,
      edgePoints: edgePoints ?? this.edgePoints,
    );
  }
}

class ContactAngleScreen extends StatefulWidget {
  const ContactAngleScreen({super.key});

  @override
  State<ContactAngleScreen> createState() => _ContactAngleScreenState();
}

class _ContactAngleScreenState extends State<ContactAngleScreen> {
  final ImagePicker _picker = ImagePicker();
  final TransformationController _transformController = TransformationController();

  File? _imageFile;
  ui.Image? _decodedImage;
  ui.Image? _refImage;

  WorkflowMode _workflowMode = WorkflowMode.fullAuto;
  BaselineMode _baselineMode = BaselineMode.autoMaxWidth;
  EditMode _editMode = EditMode.viewZoom;

  double _baselineY = 0;
  double? _autoBaselineY;
  double _dotSize = 1.0;

  bool _showEdgeDots = true;
  bool _showEllipse = true;
  bool _showTangents = true;
  bool _manualContactsActive = false;
  bool _isProcessing = false;
  bool _isSavingImage = false;

  Offset? _activeDragPoint;
  ContactAngleResult? _result;
  final List> _history = [];

  Future<void> _pickImage(ImageSource source) async {
    final picked = await _picker.pickImage(source: source, imageQuality: 100);
    if (picked == null) return;

    final file = File(picked.path);
    final bytes = await file.readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();

    setState(() {
      _imageFile = file;
      _decodedImage = frame.image;
      _workflowMode = WorkflowMode.fullAuto;
      _baselineMode = BaselineMode.autoMaxWidth;
      _editMode = EditMode.viewZoom;
      _autoBaselineY = null;
      _result = null;
      _manualContactsActive = false;
      _transformController.value = Matrix4.identity();
    });

    await _analyzeDroplet(frame.image, keepManualContacts: false);
  }

  Future<void> _pickRefImage(ImageSource source) async {
    final picked = await _picker.pickImage(source: source, imageQuality: 100);
    if (picked == null) return;
    final bytes = await File(picked.path).readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    setState(() => _refImage = frame.image);
    if (_decodedImage != null) {
      await _analyzeDroplet(_decodedImage!, keepManualContacts: false);
    }
  }

  double _detectBaselineFromMaxWidth(
    Float32List gray,
    int width,
    int height,
    double threshold,
  ) {
    int bestY = (height * 0.75).round();
    int maxSpan = 0;
    final int startY = (height * 0.15).round().clamp(2, height - 3);
    final int endY = (height * 0.92).round().clamp(startY + 1, height - 2);

    for (int y = startY; y < endY; y++) {
      int run = 0;
      int rowMax = 0;
      for (int x = 2; x < width - 2; x++) {
        if (gray[y * width + x] < threshold) {
          run++;
          if (run > rowMax) rowMax = run;
        } else {
          run = 0;
        }
      }
      if (rowMax >= maxSpan && rowMax > 15) {
        maxSpan = rowMax;
        bestY = y;
      }
    }
    return bestY.toDouble();
  }

  Future<void> _analyzeDroplet(ui.Image image, {required bool keepManualContacts}) async {
    setState(() => _isProcessing = true);
    try {
      final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (byteData == null) return;
      final rgba = byteData.buffer.asUint8List();

      final w = image.width;
      final h = image.height;

      final gray = Float32List(w * h);
      for (int i = 0; i < w * h; i++) {
        gray[i] = 0.299 * rgba[i * 4] + 0.587 * rgba[i * 4 + 1] + 0.114 * rgba[i * 4 + 2];
      }

      final workingGray = Float32List(w * h);
      if (_refImage != null && _refImage!.width == w && _refImage!.height == h) {
        final refData = await _refImage!.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (refData != null) {
          final refRgba = refData.buffer.asUint8List();
          for (int i = 0; i < w * h; i++) {
            final refLum = 0.299 * refRgba[i * 4] + 0.587 * refRgba[i * 4 + 1] + 0.114 * refRgba[i * 4 + 2];
            workingGray[i] = (255.0 - (gray[i] - refLum).abs()).clamp(0.0, 255.0);
          }
        } else {
          workingGray.setAll(0, gray);
        }
      } else {
        workingGray.setAll(0, gray);
      }

      final hist = List<int>.filled(256, 0);
      for (int i = 0; i < w * h; i++) {
        hist[workingGray[i].round().clamp(0, 255)]++;
      }
      final threshold = _otsuThreshold(hist, w * h).toDouble();

      final autoY = _detectBaselineFromMaxWidth(workingGray, w, h, threshold);
      _autoBaselineY = autoY;
      if (_baselineMode == BaselineMode.autoMaxWidth) {
        _baselineY = autoY;
      }

      final baseY = _baselineY.clamp(10.0, h - 10.0).round();

      final edgePoints = <Offset>[];
      int darkPixels = 0;
      for (int y = 2; y < baseY - 1; y++) {
        for (int x = 2; x < w - 2; x++) {
          final idx = y * w + x;
          if (workingGray[idx] >= threshold) continue;
          darkPixels++;

          final gx = (workingGray[y * w + (x + 1)] - workingGray[y * w + (x - 1)]).abs();
          final gy = (workingGray[(y + 1) * w + x] - workingGray[(y - 1) * w + x]).abs();
          final mag = math.sqrt(gx * gx + gy * gy);

          final isBoundary = workingGray[y * w + (x - 1)] >= threshold ||
              workingGray[y * w + (x + 1)] >= threshold ||
              workingGray[(y - 1) * w + x] >= threshold ||
              workingGray[(y + 1) * w + x] >= threshold;

          if (isBoundary && mag > 12) {
            edgePoints.add(Offset(x.toDouble(), y.toDouble()));
          }
        }
      }

      if (edgePoints.length < 12) {
        throw Exception('تعذر استخراج حواف كافية للقطرة.');
      }

      double sumX = 0, sumY = 0;
      for (final p in edgePoints) {
        sumX += p.dx;
        sumY += p.dy;
      }
      final cx = sumX / edgePoints.length;
      final cy = sumY / edgePoints.length;

      double sxx = 0, syy = 0, sxy = 0;
      for (final p in edgePoints) {
        final dx = p.dx - cx;
        final dy = p.dy - cy;
        sxx += dx * dx;
        syy += dy * dy;
        sxy += dx * dy;
      }
      sxx /= edgePoints.length;
      syy /= edgePoints.length;
      sxy /= edgePoints.length;

      final rot = 0.5 * math.atan2(2 * sxy, sxx - syy);
      final cosR = math.cos(rot);
      final sinR = math.sin(rot);

      double maxU = 1, maxV = 1;
      for (final p in edgePoints) {
        final dx = p.dx - cx;
        final dy = p.dy - cy;
        final u = (dx * cosR + dy * sinR).abs();
        final v = (-dx * sinR + dy * cosR).abs();
        if (u > maxU) maxU = u;
        if (v > maxV) maxV = v;
      }

      final rx = maxU * 1.02;
      final ry = math.max(maxV * 1.02, (baseY - cy).abs() * 1.05);

      Offset leftContact;
      Offset rightContact;
      if (keepManualContacts && _result != null) {
        leftContact = Offset(_result!.leftContact.dx, _baselineY);
        rightContact = Offset(_result!.rightContact.dx, _baselineY);
      } else {
        final nearBase = edgePoints.where((p) => (p.dy - baseY).abs() <= 4).toList()
          ..sort((a, b) => a.dx.compareTo(b.dx));
        leftContact = nearBase.isNotEmpty
            ? nearBase.first
            : Offset(cx - rx * 0.8, baseY.toDouble());
        rightContact = nearBase.isNotEmpty
            ? nearBase.last
            : Offset(cx + rx * 0.8, baseY.toDouble());
      }

      final leftAngle = _tangentAngleDeg(cx, cy, rx, ry, rot, leftContact);
      final rightAngle = _tangentAngleDeg(cx, cy, rx, ry, rot, rightContact);
      final meanAngle = (leftAngle + rightAngle) / 2.0;

      double residualSum = 0;
      for (final p in edgePoints) {
        final dx = p.dx - cx;
        final dy = p.dy - cy;
        final u = dx * cosR + dy * sinR;
        final v = -dx * sinR + dy * cosR;
        final normDist = math.sqrt((u * u) / (rx * rx) + (v * v) / (ry * ry));
        residualSum += (normDist - 1.0).abs();
      }
      final meanResidual = residualSum / edgePoints.length;
      final errorPercent = ((meanResidual * 100.0) + (leftAngle - rightAngle).abs() * 0.15)
          .clamp(0.1, 99.9);

      final res = ContactAngleResult(
        leftAngleDeg: leftAngle,
        rightAngleDeg: rightAngle,
        meanAngleDeg: meanAngle,
        areaPx2: darkPixels.toDouble(),
        ellipseAreaPx2: math.pi * rx * ry,
        errorPercent: errorPercent,
        center: Offset(cx, cy),
        rx: rx,
        ry: ry,
        rotationRad: rot,
        leftContact: leftContact,
        rightContact: rightContact,
        edgePoints: edgePoints,
      );

      setState(() => _result = res);
      _recordHistory(sourceLabel: keepManualContacts ? 'manual_base' : 'auto');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تنبيه أثناء التحليل: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  void _updateManualContact(Offset newPt, {required bool isLeft}) {
    final res = _result;
    final img = _decodedImage;
    if (res == null || img == null) return;

    final clamped = Offset(
      newPt.dx.clamp(0.0, img.width.toDouble()),
      newPt.dy.clamp(0.0, img.height.toDouble()),
    );
    final left = isLeft ? clamped : res.leftContact;
    final right = isLeft ? res.rightContact : clamped;

    final midX = (left.dx + right.dx) / 2.0;
    final baseY = (left.dy + right.dy) / 2.0;
    final spanX = math.max(10.0, (right.dx - left.dx).abs());

    double minY = baseY;
    for (final p in res.edgePoints) {
      if (p.dx >= math.min(left.dx, right.dx) && p.dx <= math.max(left.dx, right.dx)) {
        if (p.dy < minY) minY = p.dy;
      }
    }
    final height = math.max(8.0, baseY - minY);
    final rx = spanX / 2.0;
    final ry = height;
    final center = Offset(midX, baseY);

    final leftAngle = _tangentAngleDeg(center.dx, center.dy, rx, ry, 0, left);
    final rightAngle = _tangentAngleDeg(center.dx, center.dy, rx, ry, 0, right);
    final skew = (left.dy - right.dy).abs() / math.max(1.0, height);
    final updatedError = (res.errorPercent * 0.7 + skew * 25.0).clamp(0.1, 99.9);

    setState(() {
      _workflowMode = WorkflowMode.fullManual;
      _baselineMode = BaselineMode.manual;
      _manualContactsActive = true;
      _baselineY = baseY;
      _activeDragPoint = clamped;
      _result = res.copyWith(
        center: center,
        rx: rx,
        ry: ry,
        rotationRad: 0,
        ellipseAreaPx2: math.pi * rx * ry,
        errorPercent: updatedError,
        leftContact: left,
        rightContact: right,
        leftAngleDeg: leftAngle,
        rightAngleDeg: rightAngle,
        meanAngleDeg: (leftAngle + rightAngle) / 2.0,
      );
    });
  }

  void _recordHistory({required String sourceLabel}) {
    final res = _result;
    if (res == null) return;
    _history.insert(0, {
      'time': DateTime.now().toIso8601String(),
      'mode': sourceLabel,
      'auto_base_y': (_autoBaselineY ?? _baselineY).toStringAsFixed(1),
      'baseline_y': _baselineY.toStringAsFixed(1),
      'area_px2': res.areaPx2.toStringAsFixed(0),
      'error_pct': res.errorPercent.toStringAsFixed(2),
      'left_deg': res.leftAngleDeg.toStringAsFixed(2),
      'right_deg': res.rightAngleDeg.toStringAsFixed(2),
      'mean_deg': res.meanAngleDeg.toStringAsFixed(2),
    });
  }

  int _otsuThreshold(List<int> hist, int total) {
    double sum = 0;
    for (int i = 0; i < 256; i++) sum += i * hist[i];
    double sumB = 0, varMax = -1;
    int wB = 0, threshold = 128;
    for (int t = 0; t < 256; t++) {
      wB += hist[t];
      if (wB == 0) continue;
      final wF = total - wB;
      if (wF == 0) break;
      sumB += t * hist[t];
      final mB = sumB / wB;
      final mF = (sum - sumB) / wF;
      final betweenVar = wB * wF * (mB - mF) * (mB - mF);
      if (betweenVar > varMax) {
        varMax = betweenVar;
        threshold = t;
      }
    }
    return threshold;
  }

  double _tangentAngleDeg(double cx, double cy, double rx, double ry, double rot, Offset pt) {
    final dx = pt.dx - cx;
    final dy = pt.dy - cy;
    final u = dx * math.cos(rot) + dy * math.sin(rot);
    final v = -dx * math.sin(rot) + dy * math.cos(rot);
    final denom = v.abs() < 1e-6 ? (v >= 0 ? 1e-6 : -1e-6) : v;
    final slopeLocal = -(u * ry * ry) / (denom * rx * rx);
    final tanRot = math.tan(rot);
    final slopeGlobal = (slopeLocal + tanRot) / (1.0 - slopeLocal * tanRot + 1e-9);
    return math.atan(slopeGlobal.abs()) * 180.0 / math.pi;
  }

  Future<Uint8List?> _buildExportPngBytes({required bool includeEdgeDots}) async {
    final img = _decodedImage;
    final res = _result;
    if (img == null || res == null) return null;

    final w = img.width.toDouble();
    final h = img.height.toDouble();
    final bannerHeight = math.max(92.0, h * 0.14);

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, w, h + bannerHeight));

    DropletPainter(
      image: img,
      baselineY: _baselineY,
      result: res,
      dotSize: _dotSize,
      showEdgeDots: includeEdgeDots,
      showEllipse: _showEllipse,
      showTangents: _showTangents,
      editMode: EditMode.viewZoom,
    ).paint(canvas, Size(w, h));

    canvas.drawRect(Rect.fromLTWH(0, h, w, bannerHeight), Paint()..color = const Color(0xFF0F172A));
    canvas.drawLine(Offset(0, h), Offset(w, h), Paint()..color = Colors.tealAccent..strokeWidth = 2);

    final autoBase = (_autoBaselineY ?? _baselineY).toStringAsFixed(1);
    final summary =
        'يسار: ${res.leftAngleDeg.toStringAsFixed(2)}°  |  '
        'يمين: ${res.rightAngleDeg.toStringAsFixed(2)}°  |  '
        'المتوسط: ${res.meanAngleDeg.toStringAsFixed(2)}°\n'
        'خط الأساس التلقائي: $autoBase px  |  الحالي: ${_baselineY.toStringAsFixed(1)} px  |  '
        'النقاط: ${includeEdgeDots ? "مع نقاط" : "بدون نقاط"}\n'
        'المساحة: ${res.areaPx2.toStringAsFixed(0)} px²  |  '
        'نسبة الخطأ: ±${res.errorPercent.toStringAsFixed(2)}%';

    final fontSize = (bannerHeight * 0.21).clamp(13.0, 28.0);
    final tp = TextPainter(
      text: TextSpan(
        text: summary,
        style: TextStyle(color: Colors.white, fontSize: fontSize, height: 1.35, fontWeight: FontWeight.w600),
      ),
      textDirection: TextDirection.rtl,
      maxLines: 3,
      ellipsis: '...',
    )..layout(maxWidth: w - 24);

    tp.paint(canvas, Offset(w - tp.width - 12, h + (bannerHeight - tp.height) / 2));

    final finalImage = await recorder.endRecording().toImage(w.round(), (h + bannerHeight).round());
    final data = await finalImage.toByteData(format: ui.ImageByteFormat.png);
    return data?.buffer.asUint8List();
  }

  Future<void> _saveImageWithOption({required bool includeEdgeDots}) async {
    if (_decodedImage == null || _result == null) return;
    setState(() => _isSavingImage = true);
    try {
      final bytes = await _buildExportPngBytes(includeEdgeDots: includeEdgeDots);
      if (bytes == null) throw Exception('تعذر توليد الصورة.');

      if (!await Gal.hasAccess(toAlbum: true)) {
        if (!await Gal.requestAccess(toAlbum: true)) {
          throw Exception('لم يتم منح إذن الوصول إلى المعرض.');
        }
      }

      final suffix = includeEdgeDots ? 'with_dots' : 'no_dots';
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/contact_angle_${suffix}_${DateTime.now().millisecondsSinceEpoch}.png');
      await file.writeAsBytes(bytes);
      await Gal.putImage(file.path, album: 'ContactAngle');

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              includeEdgeDots
                  ? 'تم حفظ الصورة (مع نقاط) في ألبوم ContactAngle.'
                  : 'تم حفظ الصورة (بدون نقاط) في ألبوم ContactAngle.',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر الحفظ: $e')));
      }
    } finally {
      if (mounted) setState(() => _isSavingImage = false);
    }
  }

  void _showSaveOptionsSheet() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.grain),
              title: const Text('حفظ الصورة مع نقاط الحافة + الشريط'),
              onTap: () {
                Navigator.pop(ctx);
                _saveImageWithOption(includeEdgeDots: true);
              },
            ),
            ListTile(
              leading: const Icon(Icons.hide_source),
              title: const Text('حفظ الصورة بدون نقاط + الشريط'),
              onTap: () {
                Navigator.pop(ctx);
                _saveImageWithOption(includeEdgeDots: false);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _exportCsv() async {
    if (_history.isEmpty) return;
    final b = StringBuffer();
    b.writeln('timestamp,mode,auto_base_y,baseline_y,area_px2,error_pct,left_deg,right_deg,mean_deg');
    for (final r in _history) {
      b.writeln(
        '${r['time']},${r['mode']},${r['auto_base_y']},${r['baseline_y']},${r['area_px2']},${r['error_pct']},${r['left_deg']},${r['right_deg']},${r['mean_deg']}',
      );
    }
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/contact_angles_${DateTime.now().millisecondsSinceEpoch}.csv');
    await file.writeAsString(b.toString());
    await Share.shareXFiles([XFile(file.path)], text: 'نتائج قياس زاوية التماس (CSV)');
  }

  @override
  Widget build(BuildContext context) {
    final img = _decodedImage;
    return Scaffold(
      appBar: AppBar(
        title: const Text('قياس زاوية التماس'),
        actions: [
          if (_result != null)
            IconButton(
              onPressed: _isSavingImage ? null : _showSaveOptionsSheet,
              icon: _isSavingImage
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.save_alt),
              tooltip: 'حفظ الصورة',
            ),
          IconButton(
            onPressed: _exportCsv,
            icon: const Icon(Icons.download),
            tooltip: 'تصدير CSV',
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: () => _pickImage(ImageSource.gallery),
                    icon: const Icon(Icons.photo_library),
                    label: const Text('المعرض'),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => _pickImage(ImageSource.camera),
                    icon: const Icon(Icons.camera_alt),
                    label: const Text('الكاميرا'),
                  ),
                ),
                const SizedBox(width: 6),
                OutlinedButton(
                  onPressed: () => _pickRefImage(ImageSource.gallery),
                  child: Text(_refImage == null ? 'مرجع' : 'مرجع ✓'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
            child: SegmentedButton<WorkflowMode>(
              segments: const [
                ButtonSegment(value: WorkflowMode.fullAuto, icon: Icon(Icons.auto_awesome), label: Text('تلقائي بالكامل')),
                ButtonSegment(value: WorkflowMode.fullManual, icon: Icon(Icons.tune), label: Text('يدوي بالكامل')),
              ],
              selected: {_workflowMode},
              onSelectionChanged: (s) async {
                final m = s.first;
                setState(() {
                  _workflowMode = m;
                  if (m == WorkflowMode.fullAuto) {
                    _baselineMode = BaselineMode.autoMaxWidth;
                    _manualContactsActive = false;
                    _editMode = EditMode.viewZoom;
                  } else {
                    _baselineMode = BaselineMode.manual;
                    _editMode = EditMode.baseline;
                  }
                });
                if (m == WorkflowMode.fullAuto && img != null) {
                  await _analyzeDroplet(img, keepManualContacts: false);
                }
              },
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
            child: SegmentedButton<EditMode>(
              segments: const [
                ButtonSegment(value: EditMode.viewZoom, icon: Icon(Icons.zoom_in), label: Text('تكبير')),
                ButtonSegment(value: EditMode.baseline, icon: Icon(Icons.horizontal_rule), label: Text('خط الأساس')),
                ButtonSegment(value: EditMode.leftContact, icon: Icon(Icons.pan_tool_alt), label: Text('سحب يسار')),
                ButtonSegment(value: EditMode.rightContact, icon: Icon(Icons.pan_tool_alt), label: Text('سحب يمين')),
              ],
              selected: {_editMode},
              onSelectionChanged: (s) => setState(() {
                _editMode = s.first;
                if (_editMode != EditMode.viewZoom) {
                  _workflowMode = WorkflowMode.fullManual;
                  if (_editMode == EditMode.baseline) _baselineMode = BaselineMode.manual;
                }
              }),
            ),
          ),
          Expanded(
            child: img == null
                ? const Center(child: Text('اختر صورة جانبية للقطرة لبدء القياس'))
                : LayoutBuilder(
                    builder: (context, constraints) {
                      final imgW = img.width.toDouble();
                      final imgH = img.height.toDouble();
                      final scale = math.min(constraints.maxWidth / imgW, constraints.maxHeight / imgH);
                      final offsetX = (constraints.maxWidth - imgW * scale) / 2;
                      final offsetY = (constraints.maxHeight - imgH * scale) / 2;

                      Offset toImg(Offset local) => Offset(
                            ((local.dx - offsetX) / scale).clamp(0.0, imgW),
                            ((local.dy - offsetY) / scale).clamp(0.0, imgH),
                          );

                      return Stack(
                        children: [
                          InteractiveViewer(
                            transformationController: _transformController,
                            panEnabled: _editMode == EditMode.viewZoom,
                            scaleEnabled: _editMode == EditMode.viewZoom,
                            minScale: 1.0,
                            maxScale: 14.0,
                            child: Center(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTapDown: _editMode == EditMode.viewZoom
                                    ? null
                                    : (d) async {
                                        final pt = toImg(d.localPosition);
                                        if (_editMode == EditMode.baseline) {
                                          setState(() {
                                            _baselineMode = BaselineMode.manual;
                                            _baselineY = pt.dy;
                                          });
                                          await _analyzeDroplet(img, keepManualContacts: true);
                                        } else if (_editMode == EditMode.leftContact) {
                                          _updateManualContact(pt, isLeft: true);
                                        } else if (_editMode == EditMode.rightContact) {
                                          _updateManualContact(pt, isLeft: false);
                                        }
                                      },
                                onPanUpdate: _editMode == EditMode.viewZoom
                                    ? null
                                    : (d) {
                                        final pt = toImg(d.localPosition);
                                        if (_editMode == EditMode.baseline) {
                                          setState(() {
                                            _baselineMode = BaselineMode.manual;
                                            _baselineY = pt.dy;
                                          });
                                        } else if (_editMode == EditMode.leftContact) {
                                          _updateManualContact(pt, isLeft: true);
                                        } else if (_editMode == EditMode.rightContact) {
                                          _updateManualContact(pt, isLeft: false);
                                        }
                                      },
                                onPanEnd: (_) async {
                                  setState(() => _activeDragPoint = null);
                                  if (_editMode == EditMode.baseline) {
                                    await _analyzeDroplet(img, keepManualContacts: true);
                                  } else if (_editMode != EditMode.viewZoom) {
                                    _recordHistory(sourceLabel: 'manual_drag');
                                  }
                                },
                                child: SizedBox(
                                  width: imgW,
                                  height: imgH,
                                  child: CustomPaint(
                                    painter: DropletPainter(
                                      image: img,
                                      baselineY: _baselineY,
                                      result: _result,
                                      dotSize: _dotSize,
                                      showEdgeDots: _showEdgeDots,
                                      showEllipse: _showEllipse,
                                      showTangents: _showTangents,
                                      editMode: _editMode,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (_activeDragPoint != null &&
                              (_editMode == EditMode.leftContact || _editMode == EditMode.rightContact))
                            Positioned(
                              top: 10,
                              left: 10,
                              child: Container(
                                width: 112,
                                height: 112,
                                decoration: BoxDecoration(
                                  border: Border.all(color: Colors.amberAccent, width: 2),
                                  borderRadius: BorderRadius.circular(12),
                                  color: Colors.black,
                                ),
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: FittedBox(
                                    fit: BoxFit.none,
                                    child: Transform.scale(
                                      scale: 4.0,
                                      child: Transform.translate(
                                        offset: -_activeDragPoint!,
                                        child: SizedBox(
                                          width: imgW,
                                          height: imgH,
                                          child: CustomPaint(
                                            painter: DropletPainter(
                                              image: img,
                                              baselineY: _baselineY,
                                              result: _result,
                                              dotSize: _dotSize,
                                              showEdgeDots: _showEdgeDots,
                                              showEllipse: _showEllipse,
                                              showTangents: _showTangents,
                                              editMode: _editMode,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            child: Column(
              children: [
                Row(
                  children: [
                    const Text('النقطة:'),
                    Expanded(
                      child: Slider(
                        value: _dotSize,
                        min: 0.5,
                        max: 3.0,
                        divisions: 25,
                        onChanged: (v) => setState(() => _dotSize = v),
                      ),
                    ),
                    FilterChip(label: const Text('نقاط'), selected: _showEdgeDots, onSelected: (v) => setState(() => _showEdgeDots = v)),
                    const SizedBox(width: 4),
                    FilterChip(label: const Text('منحنى'), selected: _showEllipse, onSelected: (v) => setState(() => _showEllipse = v)),
                    const SizedBox(width: 4),
                    FilterChip(label: const Text('مماس'), selected: _showTangents, onSelected: (v) => setState(() => _showTangents = v)),
                  ],
                ),
                if (img != null)
                  Row(
                    children: [
                      const Text('الأساس:'),
                      Expanded(
                        child: Slider(
                          value: _baselineY.clamp(1.0, img.height.toDouble()),
                          min: 1.0,
                          max: img.height.toDouble(),
                          onChanged: (v) => setState(() {
                            _baselineMode = BaselineMode.manual;
                            _workflowMode = WorkflowMode.fullManual;
                            _baselineY = v;
                          }),
                          onChangeEnd: (_) => _analyzeDroplet(img, keepManualContacts: true),
                        ),
                      ),
                    ],
                  ),
                if (_isProcessing)
                  const LinearProgressIndicator()
                else if (_result != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      'يسار: ${_result!.leftAngleDeg.toStringAsFixed(2)}° | '
                      'يمين: ${_result!.rightAngleDeg.toStringAsFixed(2)}° | '
                      'المتوسط: ${_result!.meanAngleDeg.toStringAsFixed(2)}°\n'
                      'المساحة: ${_result!.areaPx2.toStringAsFixed(0)} px²  |  '
                      'نسبة الخطأ: ±${_result!.errorPercent.toStringAsFixed(2)}%',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class DropletPainter extends CustomPainter {
  final ui.Image image;
  final double baselineY;
  final ContactAngleResult? result;
  final double dotSize;
  final bool showEdgeDots;
  final bool showEllipse;
  final bool showTangents;
  final EditMode editMode;

  DropletPainter({
    required this.image,
    required this.baselineY,
    required this.result,
    required this.dotSize,
    required this.showEdgeDots,
    required this.showEllipse,
    required this.showTangents,
    required this.editMode,
  });

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawImage(image, Offset.zero, Paint());
    canvas.drawLine(
      Offset(0, baselineY),
      Offset(size.width, baselineY),
      Paint()..color = Colors.greenAccent..strokeWidth = editMode == EditMode.baseline ? 2.0 : 1.0,
    );

    final res = result;
    if (res == null) return;

    if (showEdgeDots) {
      final p = Paint()..color = Colors.yellowAccent;
      for (final pt in res.edgePoints) {
        canvas.drawCircle(pt, dotSize, p);
      }
    }

    if (showEllipse) {
      canvas.save();
      canvas.translate(res.center.dx, res.center.dy);
      canvas.rotate(res.rotationRad);
      canvas.drawOval(
        Rect.fromCenter(center: Offset.zero, width: res.rx * 2, height: res.ry * 2),
        Paint()..color = Colors.cyanAccent..style = PaintingStyle.stroke..strokeWidth = 1.2,
      );
      canvas.restore();
    }

    if (showTangents) {
      _drawTangent(canvas, res.leftContact, res.leftAngleDeg, isLeft: true);
      _drawTangent(canvas, res.rightContact, res.rightAngleDeg, isLeft: false);
    }

    canvas.drawCircle(res.leftContact, editMode == EditMode.leftContact ? 6.0 : 3.0, Paint()..color = Colors.redAccent);
    canvas.drawCircle(res.rightContact, editMode == EditMode.rightContact ? 6.0 : 3.0, Paint()..color = Colors.orangeAccent);
  }

  void _drawTangent(Canvas canvas, Offset pt, double angleDeg, {required bool isLeft}) {
    final rad = angleDeg * math.pi / 180.0;
    final dx = (isLeft ? -1 : 1) * math.cos(rad) * 45;
    final dy = -math.sin(rad) * 45;
    canvas.drawLine(pt, Offset(pt.dx + dx, pt.dy + dy), Paint()..color = Colors.white..strokeWidth = 1.2);
  }

  @override
  bool shouldRepaint(covariant DropletPainter oldDelegate) => true;
}
