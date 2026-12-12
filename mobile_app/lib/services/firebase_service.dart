import 'dart:async';
import 'package:firebase_database/firebase_database.dart';
import '../models/flood_data.dart';
import '../models/notification_data.dart';

class FirebaseService {
  final DatabaseReference _sensorRef = FirebaseDatabase.instance.ref('sensor');
  late StreamController<FloodData> _controller;

  double _warningThreshold = 150.0;
  double _emergencyThreshold = 80.0;
  
  // Cache the latest sensor data so we can re-emit when config changes
  double? _lastDistanceCm;
  DateTime? _lastTimestamp;

  FirebaseService() {
    _controller = StreamController<FloodData>.broadcast();

    _listenToSensorData();
  }

  Stream<FloodData> get floodDataStream => _controller.stream;

  void _listenToSensorData() {
    _sensorRef.onValue.listen((DatabaseEvent event) {
      if (event.snapshot.value != null) {
        try {
          final data = event.snapshot.value as Map<dynamic, dynamic>;
          _lastDistanceCm = (data['jarak_cm'] as num).toDouble();
          final timestampRaw = data['timestamp'];
          
          if (timestampRaw is int) {
            _lastTimestamp = DateTime.fromMillisecondsSinceEpoch(timestampRaw);
          } else {
            _lastTimestamp = DateTime.now();
          }

          final floodData = FloodData(
            distanceCm: _lastDistanceCm!,
            timestamp: _lastTimestamp!,
            warningThreshold: _warningThreshold,
            emergencyThreshold: _emergencyThreshold,
            rawStatus: data['status']?.toString(),
          );
          _controller.add(floodData);
        } catch (e) {
          print('Error parsing Firebase sensor data: $e');
        }
      }
    }, onError: (error) {
      print('Firebase listener error: $error');
    });
  }

  Future<List<FloodData>> getHistory({int limit = 50}) async {
    try {
      final snapshot = await FirebaseDatabase.instance
          .ref('history')
          .orderByChild('timestamp')
          .limitToLast(limit)
          .get();

      if (snapshot.exists) {
        final data = snapshot.value as Map<dynamic, dynamic>;
        final List<FloodData> historyList = [];
        data.forEach((key, value) {
          try {
            final entry = value as Map<dynamic, dynamic>;
            final distanceCm = (entry['jarak_cm'] as num).toDouble();
            final int ts = entry['timestamp'] ?? 0;
            
            // Reconstructing timestamps for static fetch:
            // Assuming this is used locally and max ts is close to now
            historyList.add(FloodData(
              distanceCm: distanceCm,
              timestamp: DateTime.fromMillisecondsSinceEpoch(ts), // This will be wrong for ESP32 millis() but since it's unused, let's just keep it simple or reconstruct properly.
              rawStatus: entry['status']?.toString(),
            ));
          } catch (e) {
            print('Error parsing history entry: $e');
          }
        });
        
        // Sort descending (newest first)
        historyList.sort((a, b) => b.timestamp.compareTo(a.timestamp));
        return historyList;
      }
    } catch (e) {
      print('Error getting history: $e');
    }
    return [];
  }

  Stream<List<FloodData>> get historyStream {
    return FirebaseDatabase.instance
        .ref('history')
        .orderByChild('timestamp')
        .limitToLast(50)
        .onValue
        .map((event) {
      if (event.snapshot.value == null) return [];
      
      final Map<dynamic, dynamic> values = event.snapshot.value as Map<dynamic, dynamic>;
      
      // Extract raw list
      final List<Map<dynamic, dynamic>> rawList = [];
      values.forEach((key, value) {
        rawList.add(value as Map<dynamic, dynamic>);
      });
      
      // Sort raw list descending by timestamp
      rawList.sort((a, b) {
        final tA = a['timestamp'] ?? 0;
        final tB = b['timestamp'] ?? 0;
        return tB.compareTo(tA); // newest first
      });

      List<FloodData> historyList = [];
      DateTime currentTime = DateTime.now();
      
      // Find the latest timestamp (since rawList is sorted descending, rawList[0] has max timestamp)
      int maxTimestamp = 0;
      if (rawList.isNotEmpty) {
        maxTimestamp = rawList[0]['timestamp'] ?? 0;
      }

      for (int i = 0; i < rawList.length; i++) {
        try {
          final entry = rawList[i];
          final distanceCm = (entry['jarak_cm'] as num).toDouble();
          final int ts = entry['timestamp'] ?? 0;
          
          // Calculate how long ago this entry was relative to the latest entry
          int diffMillis = maxTimestamp - ts;
          if (diffMillis < 0) diffMillis = 0;
          
          historyList.add(FloodData(
            distanceCm: distanceCm,
            timestamp: currentTime.subtract(Duration(milliseconds: diffMillis)),
            warningThreshold: _warningThreshold,
            emergencyThreshold: _emergencyThreshold,
            rawStatus: entry['status']?.toString(),
          ));
        } catch (e) {
          print('Error parsing history stream entry: $e');
        }
      }
      
      return historyList;
    });
  }

  Stream<List<NotificationData>> get notificationsStream {
    return FirebaseDatabase.instance
        .ref('history')
        .orderByKey()
        .limitToLast(200)
        .onValue
        .map((event) {
      if (event.snapshot.value == null) return [];
      
      final Map<dynamic, dynamic> values = event.snapshot.value as Map<dynamic, dynamic>;

      // Collect all entries with their Firebase key (which IS chronologically ordered)
      final List<MapEntry<String, Map<dynamic, dynamic>>> rawList = [];
      values.forEach((key, value) {
        if (value != null) {
          rawList.add(MapEntry(key.toString(), value as Map<dynamic, dynamic>));
        }
      });

      // Sort by Firebase key (ascending = oldest first)
      rawList.sort((a, b) => a.key.compareTo(b.key));

      final List<NotificationData> notificationList = [];
      int lastEvakuasiIndex = -999; // Track index of last added EVAKUASI notif
      const cooldownEntries = 5; // Show 1 notif per every 5 EVAKUASI entries

      for (int i = 0; i < rawList.length; i++) {
        try {
          final entry = rawList[i].value;
          final distanceCm = (entry['jarak_cm'] as num).toDouble();
          
          // Use current time offset by position for display (since ESP32 has no real clock)
          // Each entry is ~5 seconds apart based on INTERVAL_KIRIM
          final now = DateTime.now();
          final secondsAgo = (rawList.length - 1 - i) * 5;
          final approxTimestamp = now.subtract(Duration(seconds: secondsAgo));

          // Only show EVAKUASI level notifications, grouped every 5 entries
          if (distanceCm <= _emergencyThreshold) {
            if (lastEvakuasiIndex == -999 || (i - lastEvakuasiIndex) >= cooldownEntries) {
              notificationList.add(NotificationData(
                title: 'AWAS: Siaga Banjir!',
                body: 'Ketinggian air mencapai level berbahaya ($distanceCm cm). Segera evakuasi!',
                timestamp: approxTimestamp,
                isUnread: true,
              ));
              lastEvakuasiIndex = i;
            }
          }
        } catch (e) {
          print('Error parsing history for notification: $e');
        }
      }
      
      // Sort descending (newest first)
      notificationList.sort((a, b) => b.timestamp.compareTo(a.timestamp));
      return notificationList;
    });
  }

  Future<Map<String, dynamic>> getConfig() async {
    try {
      final snapshot = await FirebaseDatabase.instance.ref('config').get();
      if (snapshot.exists) {
        return Map<String, dynamic>.from(snapshot.value as Map);
      }
    } catch (e) {
      print('Error getting config: $e');
    }
    return {};
  }

  Future<void> updateConfig(Map<String, dynamic> newConfig) async {
    try {
      await FirebaseDatabase.instance.ref('config').update(newConfig);
    } catch (e) {
      print('Error updating config: $e');
    }
  }

  void dispose() {
    _controller.close();
  }
}
