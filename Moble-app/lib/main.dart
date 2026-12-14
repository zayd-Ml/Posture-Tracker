import 'dart:async';

import 'dart:ui';

import 'package:bluetooth_serial_android/bluetooth_serial_android.dart';

import 'package:flutter/rendering.dart';

import 'package:material_ui/material_ui.dart';

import 'package:path/path.dart' as p;

import 'package:sqflite/sqflite.dart';

void main() {

  WidgetsFlutterBinding.ensureInitialized();

  runApp(const PostureApp());

}

enum PostureMode { standing, sitting, sittingSlouch, slouch, leaning }

class PostureRecord {

  final int? id;

  final String timestamp;

  final double relPitch;

  final double absPitch;

  final String status;

  final int slouchCount;

  final double slouchSec;

  PostureRecord({

    this.id,

    required this.timestamp,

    required this.relPitch,

    required this.absPitch,

    required this.status,

    required this.slouchCount,

    required this.slouchSec,

  });

  Map<String, dynamic> toMap() => {

        'id': id,

        'timestamp': timestamp,

        'rel_pitch': relPitch,

        'abs_pitch': absPitch,

        'status': status,

        'slouch_count': slouchCount,

        'slouch_sec': slouchSec,

      };

  factory PostureRecord.fromMap(Map<String, dynamic> map) => PostureRecord(

        id: map['id'] as int?,

        timestamp: map['timestamp'] as String,

        relPitch: (map['rel_pitch'] as num).toDouble(),

        absPitch: (map['abs_pitch'] as num).toDouble(),

        status: map['status'] as String,

        slouchCount: map['slouch_count'] as int,

        slouchSec: (map['slouch_sec'] as num).toDouble(),

      );

}

class PostureDatabase {

  static final PostureDatabase instance = PostureDatabase._init();

  static Database? _db;

  PostureDatabase._init();

  Future<Database> get database async {

    if (_db != null) return _db!;

    final dbPath = await getDatabasesPath();

    final path = p.join(dbPath, 'posture_logs.db');

    _db = await openDatabase(

      path,

      version: 1,

      onCreate: (db, version) async {

        await db.execute('''

          CREATE TABLE posture_logs (

            id INTEGER PRIMARY KEY AUTOINCREMENT,

            timestamp TEXT NOT NULL,

            rel_pitch REAL NOT NULL,

            abs_pitch REAL NOT NULL,

            status TEXT NOT NULL,

            slouch_count INTEGER NOT NULL,

            slouch_sec REAL NOT NULL

          )

        ''');

      },

    );

    return _db!;

  }

  Future<void> insertLog(PostureRecord record) async {

    final db = await database;

    await db.insert('posture_logs', record.toMap());

  }

  Future<List<PostureRecord>> recentLogs({int limit = 30}) async {

    final db = await database;

    final rows = await db.query(

      'posture_logs',

      orderBy: 'id DESC',

      limit: limit,

    );

    return rows.map((r) => PostureRecord.fromMap(r)).toList();

  }

  Future<void> clearLogs() async {

    final db = await database;

    await db.delete('posture_logs');

  }

}

class PostureApp extends StatelessWidget {

  const PostureApp({super.key});

  @override

  Widget build(BuildContext context) {

    return MaterialApp(

      title: 'ESP32 Posture Tracker',

      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF121820),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF48D6A0),
          secondary: Color(0xFF48D6A0),
          surface: Color(0xFF1C2632),
          error: Color(0xFFF16B70),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF121820),
          foregroundColor: Color(0xFFF0F4F8),
          elevation: 0,
          centerTitle: false,
        ),
        dividerColor: Color(0xFF344452),
      ),

      home: const PostureHomePage(),

    );

  }

}

class PostureHomePage extends StatefulWidget {

  const PostureHomePage({super.key});

  @override

  State<PostureHomePage> createState() => _PostureHomePageState();

}

class _PostureHomePageState extends State<PostureHomePage> {

  static const String targetDeviceName = 'ESP32_Posture_IoT';

  String btStatus = 'Starting Bluetooth...';

  bool isConnected = false;

  bool keepScanning = true;

  bool isScanningNow = false;

  bool isSittingBase = true;

  bool buzzerEnabled = false;

  int sittingAlertHours = 1;

  int slouchAlertMinutes = 30;

  double relPitch = 0.0;

  double absPitch = 0.0;

  PostureMode mode = PostureMode.standing;

  int slouchCount = 0;

  double slouchSec = 0.0;

  List<PostureRecord> logs = [];

  String _lineBuffer = '';

  DateTime _lastDbInsert = DateTime.fromMillisecondsSinceEpoch(0);

  PostureMode? _timedPosture;

  DateTime? _postureStartedAt;

  bool _postureAlertSent = false;

  Timer? _scanLoopTimer;

  Timer? _readLoopTimer;

  @override

  void initState() {

    super.initState();

    _initApp();

  }

  Future<void> _initApp() async {

    await _refreshLogs();

    await FlutterBluetoothSerial.ensurePermissions();

    _startAutoScanLoop();

  }

  void _startAutoScanLoop() {

    _scanLoopTimer?.cancel();

    _scanLoopTimer = Timer.periodic(const Duration(seconds: 4), (_) async {

      if (!keepScanning || isConnected || isScanningNow) return;

      await _scanAndConnectEsp32();

    });

    _scanAndConnectEsp32();

  }

  Future<void> _scanAndConnectEsp32() async {

    if (isConnected || isScanningNow) return;

    isScanningNow = true;

    if (mounted) {

      setState(() => btStatus = 'Scanning for $targetDeviceName...');

    }

    try {

      final paired = await FlutterBluetoothSerial.getPairedDevices();

      for (final d in paired) {

        if ((d['name'] ?? '') == targetDeviceName && d['address'] != null) {

          await _connectToAddress(d['address']!);

          return;

        }

      }

      final found = await FlutterBluetoothSerial.scanDevices();

      for (final d in found) {

        if ((d['name'] ?? '') == targetDeviceName && d['address'] != null) {

          await _connectToAddress(d['address']!);

          return;

        }

      }

      if (mounted && !isConnected) {

        setState(() => btStatus = 'ESP32 not found yet — rescanning...');

      }

    } catch (e) {

      if (mounted && !isConnected) {

        setState(() => btStatus = 'Scan error: $e');

      }

    } finally {

      isScanningNow = false;

    }

  }

  Future<void> _connectToAddress(String address) async {

    try {

      if (mounted) {

        setState(() => btStatus = 'Connecting to $address...');

      }

      await FlutterBluetoothSerial.connect(address, timeoutMs: 5000);

      if (!mounted) return;

      setState(() {

        isConnected = true;

        btStatus = 'Connected to $targetDeviceName';

      });

      _startReadLoop();

    } catch (_) {

      if (mounted) {

        setState(() {

          isConnected = false;

          btStatus = 'Connect retry...';

        });

      }

    }

  }

  void _startReadLoop() {

    _readLoopTimer?.cancel();

    _readLoopTimer = Timer.periodic(const Duration(milliseconds: 120), (_) async {

      if (!isConnected) return;

      try {

        final chunk = await FlutterBluetoothSerial.read();

        if (chunk != null && chunk.isNotEmpty) {

          _lineBuffer += chunk;

          while (_lineBuffer.contains('\n')) {

            final idx = _lineBuffer.indexOf('\n');

            final line = _lineBuffer.substring(0, idx).trim();

            _lineBuffer = _lineBuffer.substring(idx + 1);

            if (line.isNotEmpty) {

              await _handleTelemetryLine(line);

            }

          }

        }

      } catch (_) {

        _readLoopTimer?.cancel();

        _lineBuffer = '';

        if (mounted) {

          setState(() {

            isConnected = false;

            btStatus = 'Disconnected — scanning again...';

          });

        }

      }

    });

  }

  PostureMode _classifyPosture(
    String rawStatus,
    double pitch, {
    required bool sittingBase,
  }) {

    final upper = rawStatus.toUpperCase();

    if (upper == 'SLOUCH') {

      return sittingBase ? PostureMode.sittingSlouch : PostureMode.slouch;

    }

    if (upper == 'SITTING' || upper == 'SIT') {

      return pitch >= 15.0
          ? PostureMode.sittingSlouch
          : PostureMode.sitting;

    }

    if (upper == 'LEANING') {

      return PostureMode.leaning;

    }

    if (upper == 'STANDING' || upper == 'GOOD') {

      return PostureMode.standing;

    }

    // Fallback if an unmapped status string ever arrives

    if (pitch >= 15.0) {
      return sittingBase ? PostureMode.sittingSlouch : PostureMode.slouch;
    }

    if (!sittingBase && pitch <= -12.0) return PostureMode.leaning;

    return sittingBase ? PostureMode.sitting : PostureMode.standing;

  }

  Future<void> _handleTelemetryLine(String line) async {

    // Expected ESP32 CSV: rel_pitch,abs_pitch,status,slouch_count,slouch_sec

    final parts = line.split(',');

    if (parts.length < 5) return;

    final pRel = double.tryParse(parts[0]) ?? relPitch;

    final pAbs = double.tryParse(parts[1]) ?? absPitch;

    final statusStr = parts[2].trim();

    final count = int.tryParse(parts[3]) ?? slouchCount;

    final sec = double.tryParse(parts[4]) ?? slouchSec;

    final upperStatus = statusStr.toUpperCase();

    bool nextSittingBase = isSittingBase;

    if (upperStatus == 'SITTING' || upperStatus == 'SIT') {

      nextSittingBase = true;

    } else if (upperStatus == 'STANDING' || upperStatus == 'LEANING' || upperStatus == 'GOOD') {

      nextSittingBase = false;

    }
    
    final nextMode = _classifyPosture(
      statusStr,
      pRel,
      sittingBase: nextSittingBase,
    );

    final bool stateChanged = nextMode != mode || count != slouchCount;

    if (!mounted) return;

    setState(() {

      relPitch = pRel;

      absPitch = pAbs;

      isSittingBase = nextSittingBase;

      mode = nextMode;

      slouchCount = count;

      slouchSec = sec;

    });

    final now = DateTime.now();

    await _updatePostureAlert(nextMode, now);

    final bool timeElapsed = now.difference(_lastDbInsert).inSeconds >= 3;

    if (stateChanged || timeElapsed) {

      _lastDbInsert = now;

      await PostureDatabase.instance.insertLog(

        PostureRecord(

          timestamp: now.toIso8601String(),

          relPitch: pRel,

          absPitch: pAbs,

          status: nextMode.name.toUpperCase(),

          slouchCount: count,

          slouchSec: sec,

        ),

      );

      await _refreshLogs();

    }

  }

  Future<void> _updatePostureAlert(PostureMode currentMode, DateTime now) async {

    if (currentMode != PostureMode.sitting &&
      currentMode != PostureMode.sittingSlouch &&
      currentMode != PostureMode.slouch) {

      if (_postureAlertSent) {

        await _sendCommand('BUZZ_OFF');

        if (mounted) setState(() => buzzerEnabled = false);

      }

      _timedPosture = null;

      _postureStartedAt = null;

      _postureAlertSent = false;

      return;

    }

    if (_timedPosture != currentMode) {

      _timedPosture = currentMode;

      _postureStartedAt = now;

      _postureAlertSent = false;

    }

    final startedAt = _postureStartedAt;

    if (startedAt == null || _postureAlertSent) return;

    final elapsed = now.difference(startedAt);

    final threshold = currentMode == PostureMode.sitting

      ? Duration(hours: sittingAlertHours)

      : Duration(minutes: slouchAlertMinutes);

    if (elapsed >= threshold && !buzzerEnabled) {

      _postureAlertSent = true;

      if (mounted) setState(() => buzzerEnabled = true);

      await _sendCommand('BUZZ_ON');

    }

  }

  Future<void> _refreshLogs() async {

    final items = await PostureDatabase.instance.recentLogs(limit: 1000);

    if (mounted) {

      setState(() => logs = items);

    }

  }

  DateTime _dateOnly(DateTime date) => DateTime(date.year, date.month, date.day);

  String _weekdayName(DateTime date) {

    const names = ['MON', 'TUE', 'WED', 'THU', 'FRI', 'SAT', 'SUN'];

    return names[date.weekday - 1];

  }

  Color _hourStatusColor(DateTime day, int hour) {
    final records = logs.where((record) {
      final timestamp = DateTime.tryParse(record.timestamp);
      if (timestamp == null) return false;
      return _dateOnly(timestamp) == day && timestamp.hour == hour;
    });

    if (records.isEmpty) return const Color(0xFF858585);

    bool hasSlouch = false;
    bool hasDown = false;

    for (final record in records) {
      final status = record.status.toUpperCase();
      if (status == 'SLOUCH' || status == 'SITTING_SLOUCH') hasSlouch = true;
      if (status == 'LEANING' || status == 'SITTING') hasDown = true;
    }

    if (hasSlouch) return const Color(0xFFA0002B);
    if (hasDown) return const Color(0xFFF58227);
    return const Color(0xFF20C87A);
  }

  Widget _buildWeeklyPostureGrid() {
    final today = _dateOnly(DateTime.now());

    Widget legendItem(Color color, String label) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(3),
            ),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: const TextStyle(
              color: Color(0xFF9BA9B7),
              fontSize: 11,
            ),
          ),
        ],
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF1C2632),
        borderRadius: BorderRadius.circular(18),
      ),
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Weekly activity',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFFF0F4F8),
                ),
              ),
              Text(
                '${today.subtract(const Duration(days: 6)).day.toString().padLeft(2, '0')} – ${today.day.toString().padLeft(2, '0')}',
                style: const TextStyle(
                  color: Color(0xFF9BA9B7),
                  fontSize: 11,
                ),
              ),
            ],
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: constraints.maxWidth),
                  child: Center(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                  SizedBox(
                    width: 25,
                    child: Column(
                      verticalDirection: VerticalDirection.down,
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: ['24', '18', '12', '06', '00']
                          .map(
                            (hour) => Text(
                              hour,
                              style: const TextStyle(
                                color: Color(0xFF9BA9B7),
                                fontSize: 9,
                              ),
                            ),
                          )
                          .toList(),
                    ),
                  ),
                  const SizedBox(width: 5),
                  for (int dayIndex = 6; dayIndex >= 0; dayIndex--) ...[
                    Builder(
                      builder: (context) {
                        final day =
                            today.subtract(Duration(days: dayIndex));
                        return Container(
                          width: 39,
                          margin: const EdgeInsets.only(right: 50),
                          child: Column(
                            children: [
                              Text(
                                _weekdayName(day),
                                style: const TextStyle(
                                  color: Color(0xFFC7D3DF),
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Expanded(
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(7),
                                  child: Column(
                                    verticalDirection: VerticalDirection.down,
                                    children: [
                                      for (int hour = 23; hour >= 0; hour--)
                                        Expanded(
                                          child: Container(
                                            width: double.infinity,
                                            color: _hourStatusColor(day, hour),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 7),
          Wrap(
            spacing: 13,
            runSpacing: 8,
            children: [
              legendItem(const Color(0xFFA0002B), 'Bad'),
              legendItem(const Color(0xFF20C87A), 'Good'),
              legendItem(const Color(0xFFF58227), 'Down'),
              legendItem(const Color(0xFF858585), 'No data / Off'),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _sendCommand(String cmd) async {

    if (!isConnected) return;

    try {

      await FlutterBluetoothSerial.write('$cmd\n');

    } catch (_) {

      // Ignore transient write error; read loop handles disconnect

    }

  }

  Future<void> _toggleBuzzer(bool enabled) async {

    setState(() => buzzerEnabled = enabled);

    await _sendCommand(enabled ? 'BUZZ_ON' : 'BUZZ_OFF');

  }

  void _openSettings() {

    Navigator.of(context).push(

      MaterialPageRoute<void>(

        builder: (_) => _SettingsPage(

          isConnected: isConnected,

          buzzerEnabled: buzzerEnabled,

          sittingAlertHours: sittingAlertHours,

          slouchAlertMinutes: slouchAlertMinutes,

          onBuzzerChanged: _toggleBuzzer,

          onSittingAlertHoursChanged: (value) {

            setState(() => sittingAlertHours = value);

          },

          onSlouchAlertMinutesChanged: (value) {

            setState(() => slouchAlertMinutes = value);

          },

        ),

      ),

    );

  }

  @override

  void dispose() {

    _scanLoopTimer?.cancel();

    _readLoopTimer?.cancel();

    FlutterBluetoothSerial.disconnect();

    super.dispose();

  }

  @override
  Widget build(BuildContext context) {
        final statusColor = mode == PostureMode.slouch ||
          mode == PostureMode.sittingSlouch
        ? const Color(0xFFA0002B)
        : (mode == PostureMode.sitting || mode == PostureMode.leaning)
            ? const Color(0xFFF58227)
            : const Color(0xFF48D6A0);

    return Scaffold(
      backgroundColor: const Color(0xFF121820),
      appBar: AppBar(
        title: const Text('Posture Tracker',
            style: TextStyle(fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            tooltip: 'Settings',
            onPressed: _openSettings,
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Column(
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: const Color(0xFF1C2632),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  children: [
                    Icon(
                      isConnected ? Icons.bluetooth_connected : Icons.bluetooth_searching,
                      color: isConnected ? const Color(0xFF48D6A0) : const Color(0xFFF2B84B),
                      size: 23,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(isConnected ? 'Device connected' : 'Connecting device',
                              style: const TextStyle(
                                color: Color(0xFFF0F4F8),
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                              )),
                          const SizedBox(height: 3),
                          Text(btStatus,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Color(0xFF9BA9B7),
                                fontSize: 11,
                              )),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                      decoration: BoxDecoration(
                        color: isConnected ? const Color(0xFF163E35) : const Color(0xFF42351F),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(isConnected ? 'ONLINE' : 'OFFLINE',
                          style: TextStyle(
                            color: isConnected ? const Color(0xFF48D6A0) : const Color(0xFFF2B84B),
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                          )),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Expanded(
                flex: 5,
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1C2632),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Column(
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text('Posture overview',
                              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            decoration: BoxDecoration(
                              color: statusColor.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Text(mode.name.toUpperCase(),
                                style: TextStyle(
                                  color: statusColor,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                )),
                          ),
                        ],
                      ),
                      Expanded(
                        child: CustomPaint(
                          painter: FiveDotPosturePainter(mode: mode, pitchDeg: relPitch),
                          child: const SizedBox(width: double.infinity),
                        ),
                      ),
                      Row(
                        children: [
                          Expanded(child: _metricCard('Tilt', '${relPitch.toStringAsFixed(1)}°')),
                          const SizedBox(width: 8),
                          Expanded(child: _metricCard('Slouches', '$slouchCount')),
                          const SizedBox(width: 8),
                          Expanded(child: _metricCard('Duration', '${slouchSec.toStringAsFixed(0)}s')),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: isConnected ? () => _sendCommand('CAL') : null,
                              icon: const Icon(Icons.center_focus_strong),
                              label: const Text('Calibrate'),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF48D6A0),
                                foregroundColor: const Color(0xFF10251E),
                                disabledBackgroundColor: const Color(0xFF344452),
                                disabledForegroundColor: const Color(0xFF9BA9B7),
                                padding: const EdgeInsets.symmetric(vertical: 13),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                              ),
                            ),
                          ),
                          const SizedBox(width: 9),
                          Expanded(
                            child: OutlinedButton(
                              onPressed: isConnected ? () => _sendCommand('RESET') : null,
                              style: OutlinedButton.styleFrom(
                                foregroundColor: const Color(0xFFC7D3DF),
                                side: const BorderSide(color: Color(0xFF405060)),
                                padding: const EdgeInsets.symmetric(vertical: 13),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                              ),
                              child: const Text('Reset stats', maxLines: 1),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Expanded(flex: 4, child: _buildWeeklyPostureGrid()),
            ],
          ),
        ),
      ),
    );
  }

  Widget _metricCard(String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 7),
      decoration: BoxDecoration(
        color: const Color(0xFF263442),
        borderRadius: BorderRadius.circular(11),
      ),
      child: Column(
        children: [
          Text(label, style: const TextStyle(color: Color(0xFF9BA9B7), fontSize: 10)),
          const SizedBox(height: 4),
          Text(value,
              style: const TextStyle(
                color: Color(0xFFF0F4F8),
                fontSize: 17,
                fontWeight: FontWeight.w700,
              )),
        ],
      ),
    );
  }
}

class _SettingsPage extends StatefulWidget {

  final bool isConnected;

  final bool buzzerEnabled;

  final int sittingAlertHours;

  final int slouchAlertMinutes;

  final ValueChanged<bool> onBuzzerChanged;

  final ValueChanged<int> onSittingAlertHoursChanged;

  final ValueChanged<int> onSlouchAlertMinutesChanged;

  const _SettingsPage({

    required this.isConnected,

    required this.buzzerEnabled,

    required this.sittingAlertHours,

    required this.slouchAlertMinutes,

    required this.onBuzzerChanged,

    required this.onSittingAlertHoursChanged,

    required this.onSlouchAlertMinutesChanged,

  });

  @override

  State<_SettingsPage> createState() => _SettingsPageState();

}

class _SettingsPageState extends State<_SettingsPage> {

  late int sittingAlertHours = widget.sittingAlertHours;

  late int slouchAlertMinutes = widget.slouchAlertMinutes;

  Widget _buildDurationSetting({
    required String title,
    required String valueLabel,
    required int value,
    required int minimum,
    required int maximum,
    required ValueChanged<int> onChanged,
  }) {
    final unit = title == 'Sitting alert' ? 'hr' : 'min';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(
            color: Color(0xFFF0F4F8), fontWeight: FontWeight.w600, fontSize: 15)),
          const SizedBox(height: 4),
          Text(valueLabel, style: const TextStyle(
            color: Color(0xFF9BA9B7), fontSize: 12)),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              IconButton(
                tooltip: 'Decrease',
                onPressed: value > minimum ? () => onChanged(value - 1) : null,
                icon: const Icon(Icons.remove_circle_outline),
                color: const Color(0xFF9BA9B7),
              ),
              Container(
                constraints: const BoxConstraints(minWidth: 76),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFF263442),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Text('$value $unit', style: const TextStyle(
                  color: Color(0xFFF0F4F8), fontWeight: FontWeight.w700)),
              ),
              IconButton(
                tooltip: 'Increase',
                onPressed: value < maximum ? () => onChanged(value + 1) : null,
                icon: const Icon(Icons.add_circle_outline),
                color: const Color(0xFF48D6A0),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF121820),
      appBar: AppBar(
        leading: IconButton(
          tooltip: 'Back',
          onPressed: () => Navigator.of(context).pop(),
          icon: const Icon(Icons.arrow_back),
        ),
        title: const Text('Settings', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          const _SettingsSectionLabel('DEVICE'),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: const Color(0xFF1C2632),
              borderRadius: BorderRadius.circular(16),
            ),
            child: SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
              secondary: const Icon(Icons.volume_up_outlined, color: Color(0xFF48D6A0)),
              title: const Text('Buzzer', style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(
                widget.isConnected ? 'Connected to ESP32' : 'Connect to ESP32 to control',
                style: const TextStyle(color: Color(0xFF9BA9B7), fontSize: 12),
              ),
              value: widget.buzzerEnabled,
              onChanged: widget.isConnected ? widget.onBuzzerChanged : null,
              activeThumbColor: const Color(0xFF48D6A0),
            ),
          ),
          const SizedBox(height: 22),
          const _SettingsSectionLabel('ALERT CONFIGURATION'),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: const Color(0xFF1C2632),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              children: [
                _buildDurationSetting(
                  title: 'Sitting alert',
                  valueLabel: 'Alert after continuous sitting',
                  value: sittingAlertHours,
                  minimum: 1,
                  maximum: 12,
                  onChanged: (value) {
                    setState(() => sittingAlertHours = value);
                    widget.onSittingAlertHoursChanged(value);
                  },
                ),
                const Divider(height: 1, indent: 16, endIndent: 16),
                _buildDurationSetting(
                  title: 'Slouching alert',
                  valueLabel: 'Alert after continuous slouching',
                  value: slouchAlertMinutes,
                  minimum: 1,
                  maximum: 60,
                  onChanged: (value) {
                    setState(() => slouchAlertMinutes = value);
                    widget.onSlouchAlertMinutesChanged(value);
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsSectionLabel extends StatelessWidget {
  final String text;
  const _SettingsSectionLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Text(text,
        style: const TextStyle(
          color: Color(0xFF9BA9B7),
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 1.1,
        ));
  }
}

class FiveDotPosturePainter extends CustomPainter {

  final PostureMode mode;

  final double pitchDeg;

  FiveDotPosturePainter({required this.mode, required this.pitchDeg});

  @override

  void paint(Canvas canvas, Size size) {

    final cx = size.width * 0.45;

    double kneeY = size.height * 0.88;

    double hipY = size.height * 0.66;

    double shoulderY = size.height * 0.38;

    double headY = size.height * 0.16;

    double headDx = 0;

    double shoulderDx = 0;

    double torsoDx = 0;

    double hipDx = 0;

    double kneeDx = 0;

    Color dotColor = const Color(0xFF48D6A0);
   
    if (mode == PostureMode.sitting) {

      headDx = -6;

      shoulderDx = -6;

      torsoDx = -6;

      hipDx = -6;

      kneeDx = 42;

      hipY = size.height * 0.72;

      kneeY = size.height * 0.74;

      dotColor = const Color(0xFFF58227);

    } else if (mode == PostureMode.leaning) {
  // Sitting and reclining against a chair

      headDx = -20;
      shoulderDx = -10;
      torsoDx = -6;
      hipDx = -6;
      kneeDx = 42;
      hipY = size.height * 0.72;
      kneeY = size.height * 0.74;

  dotColor = const Color(0xFFF58227);

    } else if (mode == PostureMode.sittingSlouch) {

      headDx = 10;

      shoulderDx = -5;

      torsoDx = -6;

      hipDx = -6;

      kneeDx = 42;

      hipY = size.height * 0.72;

      kneeY = size.height * 0.74;

      dotColor = const Color(0xFFA0002B);

    } else if (mode == PostureMode.slouch) {
  // Sitting with rounded back and forward head

  headDx = 10;
  shoulderDx = -3;
  torsoDx = 0;
  hipDx = 0;
  kneeDx = 0;

  dotColor = const Color(0xFFA0002B);

  
}

    final points = [

      Offset(cx + headDx, headY),

      Offset(cx + shoulderDx, shoulderY),

      Offset(cx + torsoDx, (shoulderY + hipY) * 0.5),

      Offset(cx + hipDx, hipY),

      Offset(cx + kneeDx, kneeY),

    ];

    final linePaint = Paint()

      ..color = dotColor.withValues(alpha: 0.75)

      ..strokeWidth = 4

      ..style = PaintingStyle.stroke;

    for (int i = 0; i < points.length - 1; i++) {

      canvas.drawLine(points[i], points[i + 1], linePaint);

    }

    final dotPaint = Paint()..color = dotColor;

    final labels = ['Head', 'Shoulders', 'Torso', 'Hips', 'Knees'];

    const textStyle = TextStyle(color: Color(0xFFC7D3DF), fontSize: 11);

    for (int i = 0; i < points.length; i++) {

      canvas.drawCircle(points[i], i == 0 ? 11 : 8, dotPaint);

      final tp = TextPainter(

        text: TextSpan(text: labels[i], style: textStyle),

        textDirection: TextDirection.ltr,

      )..layout();

      tp.paint(canvas, Offset(points[i].dx + 14, points[i].dy - 7));

    }

  }

  @override

  bool shouldRepaint(covariant FiveDotPosturePainter oldDelegate) {

    return oldDelegate.mode != mode || oldDelegate.pitchDeg != pitchDeg;

  }

}
