import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

const FirebaseOptions _webFirebaseOptions = FirebaseOptions(
	apiKey: 'AIzaSyAXaNJnqgGhS9F1qa6p6WNHr20Xz9Vp5Qc',
	authDomain: 'mfu-chack-name.firebaseapp.com',
	projectId: 'mfu-chack-name',
	storageBucket: 'mfu-chack-name.firebasestorage.app',
	messagingSenderId: '259274221421',
	appId: '1:259274221421:web:0ff83e349b8662e21f1c64',
);

class SmartClassApp extends StatelessWidget {
	const SmartClassApp({super.key});

	@override
	Widget build(BuildContext context) {
		return MaterialApp(
			debugShowCheckedModeBanner: false,
			home: FutureBuilder<FirebaseApp>(
				future: kIsWeb
						? Firebase.initializeApp(options: _webFirebaseOptions)
						: Firebase.initializeApp(),
				builder: (context, snapshot) {
					if (snapshot.connectionState != ConnectionState.done) {
						return const _LoadingScaffold(title: 'กำลังเริ่มต้นระบบ', message: 'กรุณารอสักครู่...');
					}
					if (snapshot.hasError) {
						return _ErrorScaffold(
							title: 'เริ่มต้น Firebase ไม่สำเร็จ',
							message: 'กรุณาตั้งค่า Firebase ของโปรเจกต์ก่อนใช้งานจริง',
							detail: snapshot.error.toString(),
						);
					}
					return const SmartClassPage();
				},
			),
		);
	}
}

enum _FlowStep {
	home,
	verifyLocation,
	scanQr,
	loading,
	exerciseForm,
	checkoutForm,
}

enum _ActionMode { startClass, endClass }

class _IndexedText {
	const _IndexedText(this.index, this.text);

	final int index;
	final String text;
}

class SmartClassPage extends StatefulWidget {
	const SmartClassPage({super.key});

	@override
	State<SmartClassPage> createState() => _SmartClassPageState();
}

class _SmartClassPageState extends State<SmartClassPage> {
	// Firestore schema (matches your screenshots). Change only if your names differ.
	static const String kSubjectCollection = 'subject';
	static const String kAttendanceCollection = '0';
	static const String kCounterDocPath = 'counters/checkin';

	final FirebaseFirestore _firestore = FirebaseFirestore.instance;
	final MobileScannerController _scannerController = MobileScannerController();

	_FlowStep _step = _FlowStep.home;
	_ActionMode? _mode;
	String? _error;
	bool _busy = false;

	// Session state
	String? _sessionId;
	String? _studentLabel;

	// Start-class captured data
	Position? _startPosition;
	String? _startQrRaw;
	String? _subjectId;
	String? _subjectName;

	// End-class captured data
	Position? _endPosition;
	String? _endQrRaw;

	// Exercise
	List<String> _checkinQuestions = const [];
	final Map<String, TextEditingController> _checkinControllers = {};

	List<String> _checkoutQuestions = const [];
	final Map<String, TextEditingController> _checkoutControllers = {};

	bool get _hasActiveSession => _sessionId != null;

	@override
	void dispose() {
		_scannerController.dispose();
		for (final c in _checkinControllers.values) {
			c.dispose();
		}
		for (final c in _checkoutControllers.values) {
			c.dispose();
		}
		super.dispose();
	}

	void _setStep(_FlowStep step, {String? error, bool busy = false}) {
		if (!mounted) return;
		setState(() {
			_step = step;
			_error = error;
			_busy = busy;
		});
	}

	Future<void> _begin(_ActionMode mode) async {
		_mode = mode;
		_setStep(_FlowStep.verifyLocation, error: null, busy: false);
		await _verifyLocation();
	}

	Future<void> _verifyLocation() async {
		_setStep(_FlowStep.verifyLocation, error: null, busy: true);
		try {
			final enabled = await Geolocator.isLocationServiceEnabled();
			if (!enabled) {
				throw Exception('กรุณาเปิด Location Services ก่อน');
			}

			var permission = await Geolocator.checkPermission();
			if (permission == LocationPermission.denied) {
				permission = await Geolocator.requestPermission();
			}
			if (permission == LocationPermission.denied) {
				throw Exception('ไม่ได้รับอนุญาตให้เข้าถึงตำแหน่ง');
			}
			if (permission == LocationPermission.deniedForever) {
				throw Exception('ถูกปฏิเสธถาวร กรุณาไปเปิดสิทธิ์ตำแหน่งใน Settings');
			}

			final position = await Geolocator.getCurrentPosition(
				desiredAccuracy: LocationAccuracy.high,
			);

			if (_mode == _ActionMode.startClass) {
				_startPosition = position;
			} else {
				_endPosition = position;
			}

			_scannerController.start();
			_setStep(_FlowStep.scanQr, error: null, busy: false);
		} catch (e) {
			_setStep(_FlowStep.verifyLocation, error: e.toString(), busy: false);
		}
	}

	Future<void> _onQrDetected(String rawValue) async {
		// Avoid double triggers
		if (_busy) return;
		_setStep(_FlowStep.loading, error: null, busy: true);
		await _scannerController.stop();

		try {
			if (_mode == _ActionMode.startClass) {
				_startQrRaw = rawValue;
				await _startClassFlow(subjectId: rawValue);
			} else {
				_endQrRaw = rawValue;
				await _prepareCheckoutFlow(subjectId: rawValue);
			}
		} catch (e) {
			_setStep(_FlowStep.scanQr, error: e.toString(), busy: false);
			_scannerController.start();
		}
	}

	Future<void> _startClassFlow({required String subjectId}) async {
		final position = _startPosition;
		final qrRaw = _startQrRaw;
		if (position == null) throw Exception('ไม่พบข้อมูลตำแหน่งเริ่มคราส');
		if (qrRaw == null || qrRaw.isEmpty) throw Exception('QR ไม่ถูกต้อง');

		final subjectSnap = await _firestore.doc('$kSubjectCollection/$subjectId').get();
		if (!subjectSnap.exists) {
			throw Exception('ไม่พบวิชาในฐานข้อมูล: $subjectId');
		}
		final subjectData = subjectSnap.data() ?? <String, dynamic>{};
		final subjectName = _inferSubjectName(subjectData, subjectId) ?? subjectId;
		final checkinQuestions = _parseNumberedQuestions(subjectData, prefix: 'Question');
		if (checkinQuestions.isEmpty) {
			throw Exception('วิชานี้ยังไม่มีคำถาม (Question1, Question2, ...)');
		}
		final checkoutSlots = _maxNumberedIndex(subjectData, prefix: 'Check-out-Question');

		_resetControllers(_checkinControllers);
		_checkinQuestions = checkinQuestions;
		for (final q in checkinQuestions) {
			_checkinControllers[q] = TextEditingController();
		}

		final counterRef = _firestore.doc(kCounterDocPath);

		late final int assignedNumber;
		late final String attendanceDocId;
		await _firestore.runTransaction((txn) async {
			final counterSnap = await txn.get(counterRef);
			final data = counterSnap.data() as Map<String, dynamic>?;
			final current = (data?['nextStudentNumber'] as num?)?.toInt() ?? 0;
			final next = current + 1;
			assignedNumber = next;
			attendanceDocId = (next - 1).toString();

			txn.set(counterRef, {'nextStudentNumber': next}, SetOptions(merge: true));

			final attendanceRef = _firestore.collection(kAttendanceCollection).doc(attendanceDocId);
			final base = <String, Object?>{
				'Students': 'นักเรียน-$assignedNumber',
				'subject': subjectId,
				'Check-in': FieldValue.serverTimestamp(),
				'Location': _positionToString(position),
			};
			for (var i = 0; i < checkinQuestions.length; i++) {
				base['Answer${i + 1}'] = '';
			}
			for (var i = 0; i < checkoutSlots; i++) {
				base['Check-out-Answer${i + 1}'] = '';
			}
			txn.set(attendanceRef, base, SetOptions(merge: true));
		});

		if (!mounted) return;
		setState(() {
			_sessionId = attendanceDocId;
			_studentLabel = 'นักเรียน-$assignedNumber';
			_subjectId = subjectId;
			_subjectName = subjectName;
			_step = _FlowStep.exerciseForm;
			_busy = false;
			_error = null;
		});
	}

	Future<void> _submitExercise() async {
		final sessionId = _sessionId;
		if (sessionId == null) {
			_setStep(_FlowStep.exerciseForm, error: 'ไม่พบ session', busy: false);
			return;
		}

		_setStep(_FlowStep.loading, error: null, busy: true);
		try {
			final update = <String, Object?>{
				'subject': _subjectId ?? '',
			};
			for (var i = 0; i < _checkinQuestions.length; i++) {
				final q = _checkinQuestions[i];
				update['Answer${i + 1}'] = _checkinControllers[q]?.text.trim() ?? '';
			}

			await _firestore.collection(kAttendanceCollection).doc(sessionId).set(
					update,
					SetOptions(merge: true),
				);

			_setStep(_FlowStep.home, error: null, busy: false);
		} catch (e) {
			_setStep(_FlowStep.exerciseForm, error: e.toString(), busy: false);
		}
	}

	Future<void> _prepareCheckoutFlow({required String subjectId}) async {
		final sessionId = _sessionId;
		final position = _endPosition;
		if (sessionId == null) throw Exception('ยังไม่มี session ที่กำลังเรียนอยู่');
		if (position == null) throw Exception('ไม่พบข้อมูลตำแหน่งจบคราส');
		if (subjectId.isEmpty) throw Exception('QR ไม่ถูกต้อง');

		if (_subjectId != null && subjectId != _subjectId) {
			throw Exception('วิชาที่สแกนไม่ตรงกับตอนเริ่มคราส');
		}

		final subjectSnap = await _firestore.doc('$kSubjectCollection/$subjectId').get();
		if (!subjectSnap.exists) throw Exception('ไม่พบวิชาในฐานข้อมูล: $subjectId');
		final subjectData = subjectSnap.data() ?? <String, dynamic>{};

		final checkoutQuestions = _parseNumberedQuestions(subjectData, prefix: 'Check-out-Question');
		if (checkoutQuestions.isEmpty) {
			await _finalizeCheckoutWithoutForm();
			return;
		}

		_resetControllers(_checkoutControllers);
		_checkoutQuestions = checkoutQuestions;
		for (final q in checkoutQuestions) {
			_checkoutControllers[q] = TextEditingController();
		}

		_setStep(_FlowStep.checkoutForm, error: null, busy: false);
	}

	Future<void> _finalizeCheckoutWithoutForm() async {
		final sessionId = _sessionId;
		final position = _endPosition;
		if (sessionId == null || position == null) return;
		await _firestore.collection(kAttendanceCollection).doc(sessionId).set(
			{
				'Check-out': FieldValue.serverTimestamp(),
				'Location-2': _positionToString(position),
			},
			SetOptions(merge: true),
		);
		_clearSession();
		_setStep(_FlowStep.home, error: null, busy: false);
	}

	Future<void> _submitCheckout() async {
		final sessionId = _sessionId;
		final position = _endPosition;
		if (sessionId == null) {
			_setStep(_FlowStep.checkoutForm, error: 'ไม่พบ session', busy: false);
			return;
		}
		if (position == null) {
			_setStep(_FlowStep.checkoutForm, error: 'ไม่พบข้อมูลตำแหน่งจบคราส', busy: false);
			return;
		}

		_setStep(_FlowStep.loading, error: null, busy: true);
		try {
			final update = <String, Object?>{
				'Check-out': FieldValue.serverTimestamp(),
				'Location-2': _positionToString(position),
			};
			for (var i = 0; i < _checkoutQuestions.length; i++) {
				final q = _checkoutQuestions[i];
				update['Check-out-Answer${i + 1}'] = _checkoutControllers[q]?.text.trim() ?? '';
			}

			await _firestore.collection(kAttendanceCollection).doc(sessionId).set(
					update,
					SetOptions(merge: true),
				);

			_clearSession();
			_setStep(_FlowStep.home, error: null, busy: false);
		} catch (e) {
			_setStep(_FlowStep.checkoutForm, error: e.toString(), busy: false);
		}
	}

	void _clearSession() {
		_sessionId = null;
		_studentLabel = null;

		_startPosition = null;
		_startQrRaw = null;
		_subjectId = null;
		_subjectName = null;

		_endPosition = null;
		_endQrRaw = null;

		_resetControllers(_checkinControllers);
		_resetControllers(_checkoutControllers);
		_checkinQuestions = const [];
		_checkoutQuestions = const [];
	}

	void _resetControllers(Map<String, TextEditingController> controllers) {
		for (final c in controllers.values) {
			c.dispose();
		}
		controllers.clear();
	}

	String _positionToString(Position p) {
		return '${p.latitude},${p.longitude} (accuracy ${p.accuracy.toStringAsFixed(1)}m)';
	}

	List<String> _parseNumberedQuestions(Map<String, dynamic> data, {required String prefix}) {
		final re = RegExp('^${RegExp.escape(prefix)}(\\d+)\$');
		// Example:
		// - prefix="Question"           matches "Question1", "Question2", ...
		// - prefix="Check-out-Question" matches "Check-out-Question1", ...
		final entries = <_IndexedText>[];
		for (final e in data.entries) {
			final m = re.firstMatch(e.key);
			if (m == null) continue;
			final idx = int.tryParse(m.group(1) ?? '');
			if (idx == null) continue;
			final text = (e.value as Object?)?.toString().trim() ?? '';
			if (text.isEmpty) continue;
			entries.add(_IndexedText(idx, text));
		}
		entries.sort((a, b) => a.index.compareTo(b.index));
		return entries.map((e) => e.text).toList(growable: false);
	}

	int _maxNumberedIndex(Map<String, dynamic> data, {required String prefix}) {
		final re = RegExp('^${RegExp.escape(prefix)}(\\d+)\$');
		var maxIndex = 0;
		for (final k in data.keys) {
			final m = re.firstMatch(k);
			if (m == null) continue;
			final idx = int.tryParse(m.group(1) ?? '');
			if (idx == null) continue;
			if (idx > maxIndex) maxIndex = idx;
		}
		return maxIndex;
	}

	String? _inferSubjectName(Map<String, dynamic> data, String subjectId) {
		for (final e in data.entries) {
			final key = e.key;
			if (key.startsWith('Question') || key.startsWith('Check-out-Question')) continue;
			if ((e.value as Object?)?.toString() == subjectId) {
				return key;
			}
		}
		return null;
	}

	PreferredSizeWidget _appBar() {
		return AppBar(
			title: const Text('Smart Class'),
			leading: _step == _FlowStep.home
					? null
					: IconButton(
							onPressed: _busy
									? null
									: () {
											_scannerController.stop();
											_setStep(_FlowStep.home, error: null, busy: false);
										},
							icon: const Icon(Icons.arrow_back),
						),
		);
	}

	@override
	Widget build(BuildContext context) {
		return Scaffold(
			appBar: _appBar(),
			body: SafeArea(
				child: Padding(
					padding: const EdgeInsets.all(16),
					child: switch (_step) {
						_FlowStep.home => _buildHome(),
						_FlowStep.verifyLocation => _buildVerifyLocation(),
						_FlowStep.scanQr => _buildScanQr(),
						_FlowStep.loading => const Center(child: CircularProgressIndicator()),
						_FlowStep.exerciseForm => _buildExerciseForm(),
						_FlowStep.checkoutForm => _buildCheckoutForm(),
					},
				),
			),
		);
	}

	Widget _errorText() {
		final error = _error;
		if (error == null || error.isEmpty) return const SizedBox.shrink();
		return Padding(
			padding: const EdgeInsets.only(top: 12),
			child: Text(
				error,
				style: const TextStyle(color: Colors.red),
			),
		);
	}

	Widget _buildHome() {
		final title = _hasActiveSession ? 'กำลังเรียนอยู่' : 'พร้อมเช็กชื่อ';
		final subtitle = _hasActiveSession
				? 'ผู้ใช้: ${_studentLabel ?? '-'}\nวิชา: ${_subjectName ?? _subjectId ?? '-'}'
				: 'กดปุ่มเพื่อเริ่มคราส';

		return Center(
			child: ConstrainedBox(
				constraints: const BoxConstraints(maxWidth: 520),
				child: Column(
					mainAxisAlignment: MainAxisAlignment.center,
					crossAxisAlignment: CrossAxisAlignment.stretch,
					children: [
						Text(title, style: Theme.of(context).textTheme.headlineSmall, textAlign: TextAlign.center),
						const SizedBox(height: 8),
						Text(subtitle, textAlign: TextAlign.center),
						const SizedBox(height: 24),
						ElevatedButton(
							onPressed: _busy
									? null
									: () {
											if (_hasActiveSession) {
												_begin(_ActionMode.endClass);
											} else {
												_begin(_ActionMode.startClass);
											}
										},
							child: Text(_hasActiveSession ? 'จบคราส' : 'เริ่มคราส'),
						),
					],
				),
			),
		);
	}

	Widget _buildVerifyLocation() {
		final modeText = _mode == _ActionMode.endClass ? 'จบคราส' : 'เริ่มคราส';
		return Center(
			child: ConstrainedBox(
				constraints: const BoxConstraints(maxWidth: 520),
				child: Column(
					mainAxisAlignment: MainAxisAlignment.center,
					crossAxisAlignment: CrossAxisAlignment.stretch,
					children: [
						Text('ยืนยันพื้นที่ปัจจุบัน ($modeText)', style: Theme.of(context).textTheme.titleLarge),
						const SizedBox(height: 12),
						const Text('ระบบจะขอสิทธิ์และอ่านพิกัดปัจจุบันเพื่อยืนยัน'),
						const SizedBox(height: 20),
						ElevatedButton(
							onPressed: _busy ? null : _verifyLocation,
							child: Text(_busy ? 'กำลังตรวจสอบ...' : 'ยืนยันพื้นที่ปัจจุบัน'),
						),
						_errorText(),
					],
				),
			),
		);
	}

	Widget _buildScanQr() {
		final modeText = _mode == _ActionMode.endClass ? 'จบคราส' : 'เริ่มคราส';
		final description = _mode == _ActionMode.endClass
				? 'สแกนเพื่อยืนยันเป็นชั้นที่สองก่อนจบคราส'
				: 'สแกนแล้วระบบจะใช้ค่าจาก QR เป็นรหัสวิชาเพื่อดึงแบบฝึกหัด';
		return Column(
			crossAxisAlignment: CrossAxisAlignment.stretch,
			children: [
				Text('สแกน QR ในห้องเรียน ($modeText)', style: Theme.of(context).textTheme.titleLarge),
				const SizedBox(height: 8),
				Text(description),
				const SizedBox(height: 12),
				Expanded(
					child: ClipRRect(
						borderRadius: BorderRadius.circular(12),
						child: MobileScanner(
							controller: _scannerController,
							onDetect: (capture) {
								final barcodes = capture.barcodes;
								if (barcodes.isEmpty) return;
								final rawValue = barcodes.first.rawValue;
								if (rawValue == null || rawValue.trim().isEmpty) return;
								_onQrDetected(rawValue.trim());
							},
						),
					),
				),
				_errorText(),
			],
		);
	}

	Widget _buildExerciseForm() {
		final subjectName = _subjectName ?? _subjectId ?? '-';
		return Column(
			crossAxisAlignment: CrossAxisAlignment.stretch,
			children: [
				Text('แบบฝึกหัด: $subjectName', style: Theme.of(context).textTheme.titleLarge),
				const SizedBox(height: 8),
				Text('ผู้ใช้: ${_studentLabel ?? '-'}'),
				const SizedBox(height: 12),
				Expanded(
					child: ListView.separated(
						itemCount: _checkinQuestions.length,
						separatorBuilder: (_, __) => const SizedBox(height: 12),
						itemBuilder: (context, index) {
							final q = _checkinQuestions[index];
							final controller = _checkinControllers[q]!;
							return Column(
								crossAxisAlignment: CrossAxisAlignment.stretch,
								children: [
									Text('ข้อ ${index + 1}: $q'),
									const SizedBox(height: 6),
									TextField(
										controller: controller,
										minLines: 1,
										maxLines: 4,
										decoration: const InputDecoration(
											border: OutlineInputBorder(),
											hintText: 'พิมพ์คำตอบ',
										),
									),
								],
							);
						},
					),
				),
				const SizedBox(height: 12),
				ElevatedButton(
					onPressed: _busy ? null : _submitExercise,
					child: const Text('ส่งแบบฟอร์ม'),
				),
				_errorText(),
			],
		);
	}

	Widget _buildCheckoutForm() {
		final subjectName = _subjectName ?? _subjectId ?? '-';
		return Column(
			crossAxisAlignment: CrossAxisAlignment.stretch,
			children: [
				Text('หลังเรียน: $subjectName', style: Theme.of(context).textTheme.titleLarge),
				const SizedBox(height: 8),
				Text('ผู้ใช้: ${_studentLabel ?? '-'}'),
				const SizedBox(height: 12),
				Expanded(
					child: ListView.separated(
						itemCount: _checkoutQuestions.length,
						separatorBuilder: (_, __) => const SizedBox(height: 12),
						itemBuilder: (context, index) {
							final q = _checkoutQuestions[index];
							final controller = _checkoutControllers[q]!;
							return Column(
								crossAxisAlignment: CrossAxisAlignment.stretch,
								children: [
									Text('ข้อ ${index + 1}: $q'),
									const SizedBox(height: 6),
									TextField(
										controller: controller,
										minLines: 1,
										maxLines: 4,
										decoration: const InputDecoration(
											border: OutlineInputBorder(),
											hintText: 'พิมพ์คำตอบ',
										),
									),
								],
							);
						},
					),
				),
				const SizedBox(height: 12),
				ElevatedButton(
					onPressed: _busy ? null : _submitCheckout,
					child: const Text('จบคราส'),
				),
				_errorText(),
			],
		);
	}
}

class _LoadingScaffold extends StatelessWidget {
	const _LoadingScaffold({required this.title, required this.message});

	final String title;
	final String message;

	@override
	Widget build(BuildContext context) {
		return Scaffold(
			appBar: AppBar(title: Text(title)),
			body: Center(
				child: Column(
					mainAxisAlignment: MainAxisAlignment.center,
					children: [
						const CircularProgressIndicator(),
						const SizedBox(height: 16),
						Text(message),
					],
				),
			),
		);
	}
}

class _ErrorScaffold extends StatelessWidget {
	const _ErrorScaffold({required this.title, required this.message, required this.detail});

	final String title;
	final String message;
	final String detail;

	@override
	Widget build(BuildContext context) {
		return Scaffold(
			appBar: AppBar(title: Text(title)),
			body: Padding(
				padding: const EdgeInsets.all(16),
				child: Column(
					crossAxisAlignment: CrossAxisAlignment.stretch,
					children: [
						Text(message, style: Theme.of(context).textTheme.titleMedium),
						const SizedBox(height: 12),
						Text(detail, style: const TextStyle(color: Colors.red)),
					],
				),
			),
		);
	}
}
