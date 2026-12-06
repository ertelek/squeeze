import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'services/cloud_compression_worker.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'screens/app_entry.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterForegroundTask.initCommunicationPort();
  runApp(const App());
}

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Squeeze!',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
      ),
      home: const AppEntry(),
    );
  }
}


/// Separate root isolate owned by Android WorkManager, not the UI.
@pragma('vm:entry-point')
Future<void> startScheduledCloudCompression() async {
  WidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('er_squeeze/cloud_worker');
  Future<void> send(String method, [Object? data]) async {
    try { await channel.invokeMethod<void>(method, data); } catch (_) {}
  }
  final worker = CloudCompressionWorker(
    scheduled: true,
    onState: (state) => unawaited(send('report', state)),
    onNotification: (title, text) => send('notify', {'title': title, 'text': text}),
  );
  channel.setMethodCallHandler((call) async {
    if (call.method == 'pause') {
      await worker.requestStop(paused: true);
    } else if (call.method == 'destroy') {
      await worker.destroy();
    }
  });
  try {
    await worker.start();
    await send('complete', true);
  } catch (_) {
    await send('complete', false);
  }
}
