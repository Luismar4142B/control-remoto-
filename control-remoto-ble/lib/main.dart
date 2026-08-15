import 'package:flutter/material.dart';
import 'dart:math';
import 'dart:async';
import 'dart:typed_data';
import 'package:flutter_joystick/flutter_joystick.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' as ble;
import 'package:flutter_bluetooth_serial/flutter_bluetooth_serial.dart'
    as classic;

void main() {
  runApp(const RobotCarApp());
}

class RobotCarApp extends StatelessWidget {
  const RobotCarApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ESP32 Dual Control',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF1E1E2C),
        colorScheme: const ColorScheme.dark(
          primary: Colors.cyanAccent,
          secondary: Colors.amberAccent,
        ),
      ),
      home: const ControlScreen(),
    );
  }
}

class ControlScreen extends StatefulWidget {
  const ControlScreen({super.key});

  @override
  State<ControlScreen> createState() => _ControlScreenState();
}

class _ControlScreenState extends State<ControlScreen> {
  // --- Estado de Conexión ---
  bool isConnected = false;
  bool isConnecting = false;
  String connectedMac = "Sin seleccionar";
  String connectionType = "Ninguno"; // "BLE" o "CLASSIC"

  // Variables BLE
  ble.BluetoothDevice? bleDevice;
  ble.BluetoothCharacteristic? bleCharacteristic;
  List<ble.ScanResult> bleScanResults = [];
  bool isBleScanning = false;

  // Variables Bluetooth Clásico
  classic.BluetoothConnection? classicConnection;
  List<classic.BluetoothDevice> classicBondedDevices = [];

  // Modo de Control e Interfaz
  String activeMode = 'RC';
  bool useJoystick = true; // true = Joystick, false = Botones 3x3

  // Terminal de Telemetría
  List<Map<String, String>> terminalLogs = [];

  // Telemetría Radar (Sumo) e IR (Línea)
  double radarAngle = 90;
  double radarDistance = 100;
  bool irLeft = false;
  bool irCenter = false;
  bool irRight = false;

  StreamSubscription? _bleScanSub;
  StreamSubscription? _bleStateSub;
  Timer? _buttonHoldTimer;

  @override
  void dispose() {
    _bleScanSub?.cancel();
    _bleStateSub?.cancel();
    _buttonHoldTimer?.cancel();
    classicConnection?.dispose();
    super.dispose();
  }

  void _showNotification(String message,
      {bool isError = false, bool isSuccess = false}) {
    if (!mounted) return;
    Color bgColor = Colors.black87;
    if (isError) bgColor = Colors.redAccent.shade700;
    if (isSuccess) bgColor = Colors.green.shade700;

    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content:
            Text(message, style: const TextStyle(fontWeight: FontWeight.bold)),
        backgroundColor: bgColor,
        duration: const Duration(seconds: 3),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _requestPermissions() async {
    await [
      Permission.bluetooth,
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.location,
    ].request();
  }

  // ==========================================
  // --- LÓGICA DE BLUETOOTH CLÁSICO (SPP) ---
  // ==========================================
  Future<void> loadClassicBondedDevices() async {
    await _requestPermissions();
    try {
      List<classic.BluetoothDevice> bonded =
          await classic.FlutterBluetoothSerial.instance.getBondedDevices();
      setState(() {
        classicBondedDevices = bonded;
      });
    } catch (e) {
      print("Error obteniendo dispositivos vinculados clásicos: $e");
    }
  }

  Future<void> connectClassicDevice(classic.BluetoothDevice device) async {
    await disconnectCurrent();

    setState(() {
      isConnecting = true;
    });

    try {
      classic.BluetoothConnection connection =
          await classic.BluetoothConnection.toAddress(device.address);

      setState(() {
        classicConnection = connection;
        isConnected = true;
        isConnecting = false;
        connectionType = "CLASSIC";
        connectedMac = "${device.name ?? 'ESP32'} (${device.address})";
      });

      _showNotification("Conectado (BT Clásico) a ${device.name}",
          isSuccess: true);

      // Escuchar datos entrantes desde el ESP32
      connection.input?.listen((Uint8List data) {
        String dataStr = String.fromCharCodes(data);
        onDataReceived(dataStr);
      }).onDone(() {
        if (isConnected) {
          setState(() {
            isConnected = false;
            connectionType = "Ninguno";
            connectedMac = "Sin seleccionar";
          });
          _showNotification("Dispositivo desconectado", isError: true);
        }
      });
    } catch (e) {
      setState(() {
        isConnecting = false;
      });
      _showNotification("Error de conexión BT Clásico: $e", isError: true);
    }
  }

  // ==========================================
  // --- LÓGICA DE BLUETOOTH LOW ENERGY (BLE) ---
  // ==========================================
  void startBleScan() async {
    await _requestPermissions();

    setState(() {
      bleScanResults.clear();
      isBleScanning = true;
    });

    try {
      await ble.FlutterBluePlus.startScan(timeout: const Duration(seconds: 5));

      _bleScanSub?.cancel();
      _bleScanSub = ble.FlutterBluePlus.scanResults.listen((results) {
        if (mounted) {
          setState(() {
            bleScanResults = results;
          });
        }
      });

      ble.FlutterBluePlus.isScanning.listen((scanning) {
        if (mounted) {
          setState(() {
            isBleScanning = scanning;
          });
        }
      });
    } catch (e) {
      print("Error escaneando BLE: $e");
    }
  }

  Future<void> connectBleDevice(ble.BluetoothDevice device) async {
    await disconnectCurrent();
    await ble.FlutterBluePlus.stopScan();

    setState(() {
      isConnecting = true;
    });

    try {
      await device.connect(timeout: const Duration(seconds: 15));

      setState(() {
        bleDevice = device;
        isConnected = true;
        isConnecting = false;
        connectionType = "BLE";
        connectedMac =
            "${device.platformName.isNotEmpty ? device.platformName : 'ESP32'} (${device.remoteId.str})";
      });

      _showNotification("Conectado (BLE) a ${device.platformName}",
          isSuccess: true);

      _bleStateSub?.cancel();
      _bleStateSub = device.connectionState.listen((state) {
        if (state == ble.BluetoothConnectionState.disconnected && isConnected) {
          setState(() {
            isConnected = false;
            connectionType = "Ninguno";
            connectedMac = "Sin seleccionar";
            bleCharacteristic = null;
            bleDevice = null;
          });
          _showNotification("Dispositivo BLE desconectado", isError: true);
        }
      });

      List<ble.BluetoothService> services = await device.discoverServices();
      for (var service in services) {
        for (var characteristic in service.characteristics) {
          if (characteristic.properties.write ||
              characteristic.properties.writeWithoutResponse) {
            bleCharacteristic = characteristic;
          }
          if (characteristic.properties.notify) {
            await characteristic.setNotifyValue(true);
            characteristic.lastValueStream.listen((value) {
              onDataReceived(String.fromCharCodes(value));
            });
          }
        }
      }
    } catch (e) {
      setState(() {
        isConnecting = false;
      });
      _showNotification("Error conectando a BLE: $e", isError: true);
    }
  }

  // --- DESCONEXIÓN GENERAL ---
  Future<void> disconnectCurrent() async {
    if (connectionType == "CLASSIC" && classicConnection != null) {
      classicConnection?.dispose();
      classicConnection = null;
    } else if (connectionType == "BLE" && bleDevice != null) {
      await bleDevice?.disconnect();
      bleDevice = null;
      bleCharacteristic = null;
    }

    setState(() {
      isConnected = false;
      connectionType = "Ninguno";
      connectedMac = "Sin seleccionar";
    });
  }

  // --- TRANSMISIÓN UNIFICADA DE COMANDOS ---
  void sendCommand(String cmd) async {
    setState(() {
      terminalLogs.insert(0, {'sent': cmd, 'received': '---'});
    });

    if (!isConnected) return;

    try {
      if (connectionType == "CLASSIC" &&
          classicConnection != null &&
          classicConnection!.isConnected) {
        classicConnection!.output.add(Uint8List.fromList(cmd.codeUnits));
        await classicConnection!.output.allSent;
      } else if (connectionType == "BLE" && bleCharacteristic != null) {
        await bleCharacteristic!.write(cmd.codeUnits, withoutResponse: true);
      }
    } catch (e) {
      print("Error transmitiendo comando [$cmd]: $e");
    }
  }

  // Ráfaga continua para botones 3x3
  void _startHoldCommand(String cmd) {
    sendCommand(cmd);
    _buttonHoldTimer?.cancel();
    _buttonHoldTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      sendCommand(cmd);
    });
  }

  void _stopHoldCommand(bool isStopButton) {
    _buttonHoldTimer?.cancel();
    if (!isStopButton) {
      sendCommand('S');
    }
  }

  // Procesar respuestas recibidas
  void onDataReceived(String rawData) {
    setState(() {
      if (terminalLogs.isNotEmpty && terminalLogs.first['received'] == '---') {
        terminalLogs.first['received'] = rawData;
      } else {
        terminalLogs.insert(0, {'sent': '---', 'received': rawData});
      }

      if (rawData.startsWith("RADAR:")) {
        var parts = rawData.replaceAll("RADAR:", "").split(",");
        if (parts.length == 2) {
          radarAngle = double.tryParse(parts[0]) ?? 90;
          radarDistance = double.tryParse(parts[1]) ?? 100;
        }
      }

      if (rawData.startsWith("LINE:")) {
        var parts = rawData.replaceAll("LINE:", "").split(",");
        if (parts.length == 3) {
          irLeft = parts[0] == "1";
          irCenter = parts[1] == "1";
          irRight = parts[2] == "1";
        }
      }
    });
  }

  void _onJoystickUpdate(StickDragDetails details) {
    if (activeMode != 'RC') return;

    String cmd = 'S';
    double x = details.x;
    double y = details.y;

    if (x.abs() < 0.2 && y.abs() < 0.2) {
      cmd = 'S';
    } else {
      if (y < -0.5 && x < -0.5) {
        cmd = 'FL';
      } else if (y < -0.5 && x > 0.5) {
        cmd = 'FR';
      } else if (y > 0.5 && x < -0.5) {
        cmd = 'BL';
      } else if (y > 0.5 && x > 0.5) {
        cmd = 'BR';
      } else if (y < -0.5) {
        cmd = 'F';
      } else if (y > 0.5) {
        cmd = 'B';
      } else if (x < -0.5) {
        cmd = 'L';
      } else if (x > 0.5) {
        cmd = 'R';
      }
    }
    sendCommand(cmd);
  }

  // --- MODAL DE DISPOSITIVOS PESTAÑAS DUALES ---
  void selectBluetoothDevice() async {
    await loadClassicBondedDevices();
    if (!mounted) return;

    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1E1E2C),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) {
        return DefaultTabController(
          length: 2,
          child: SizedBox(
            height: 420,
            child: Column(
              children: [
                Container(
                  decoration: const BoxDecoration(
                    color: Colors.black26,
                    borderRadius:
                        BorderRadius.vertical(top: Radius.circular(20)),
                  ),
                  child: const TabBar(
                    indicatorColor: Colors.cyanAccent,
                    labelColor: Colors.cyanAccent,
                    unselectedLabelColor: Colors.white54,
                    tabs: [
                      Tab(
                          icon: Icon(Icons.bluetooth),
                          text: 'BT Clásico (Vinculados)'),
                      Tab(
                          icon: Icon(Icons.bluetooth_audio),
                          text: 'BLE (Escanear)'),
                    ],
                  ),
                ),
                Expanded(
                  child: TabBarView(
                    children: [
                      _buildClassicBondedList(),
                      _buildBleScanView(),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildClassicBondedList() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(8.0),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text("Dispositivos guardados en tu teléfono:",
                  style: TextStyle(fontSize: 11, color: Colors.white70)),
              IconButton(
                icon: const Icon(Icons.refresh,
                    color: Colors.cyanAccent, size: 20),
                onPressed: loadClassicBondedDevices,
              )
            ],
          ),
        ),
        Expanded(
          child: classicBondedDevices.isEmpty
              ? const Center(
                  child: Text(
                      'No hay dispositivos vinculados.\nVincula tu ESP32 primero en los Ajustes del Teléfono.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white38)))
              : ListView.builder(
                  itemCount: classicBondedDevices.length,
                  itemBuilder: (context, index) {
                    final device = classicBondedDevices[index];
                    return Card(
                      color: Colors.black38,
                      margin: const EdgeInsets.symmetric(
                          vertical: 4, horizontal: 8),
                      child: ListTile(
                        leading: const CircleAvatar(
                          backgroundColor: Colors.cyanAccent,
                          child: Icon(Icons.bluetooth, color: Colors.black),
                        ),
                        title: Text(device.name ?? 'ESP32 Sin Nombre',
                            style: const TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 13)),
                        subtitle: Text('MAC: ${device.address}',
                            style: const TextStyle(
                                fontSize: 10, color: Colors.white60)),
                        trailing:
                            const Icon(Icons.link, color: Colors.cyanAccent),
                        onTap: () async {
                          Navigator.pop(context);
                          await connectClassicDevice(device);
                        },
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildBleScanView() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(8.0),
          child: ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
                backgroundColor: Colors.cyanAccent,
                foregroundColor: Colors.black),
            onPressed: isBleScanning ? null : startBleScan,
            icon: Icon(isBleScanning ? Icons.sync : Icons.search),
            label: Text(
                isBleScanning ? 'Escaneando BLE...' : 'Escanear BLE Cercanos'),
          ),
        ),
        Expanded(
          child: bleScanResults.isEmpty
              ? const Center(
                  child: Text('Presiona para buscar dispositivos BLE',
                      style: TextStyle(color: Colors.white38)))
              : ListView.builder(
                  itemCount: bleScanResults.length,
                  itemBuilder: (context, index) {
                    final result = bleScanResults[index];
                    final name = result.device.platformName.isNotEmpty
                        ? result.device.platformName
                        : 'Dispositivo BLE';
                    return Card(
                      color: Colors.black38,
                      margin: const EdgeInsets.symmetric(
                          vertical: 4, horizontal: 8),
                      child: ListTile(
                        leading: const CircleAvatar(
                          backgroundColor: Colors.amberAccent,
                          child: Icon(Icons.bluetooth_searching,
                              color: Colors.black),
                        ),
                        title: Text(name,
                            style: const TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 13)),
                        subtitle: Text('ID: ${result.device.remoteId.str}',
                            style: const TextStyle(
                                fontSize: 10, color: Colors.white60)),
                        trailing: Text('${result.rssi} dBm',
                            style: const TextStyle(
                                fontSize: 10, color: Colors.amberAccent)),
                        onTap: () async {
                          Navigator.pop(context);
                          await connectBleDevice(result.device);
                        },
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title:
            const Text('ESP32 Dual BT Control', style: TextStyle(fontSize: 18)),
        centerTitle: true,
        actions: [
          IconButton(
            icon: Icon(
              isConnected
                  ? Icons.bluetooth_connected
                  : Icons.bluetooth_disabled,
              color: isConnected ? Colors.greenAccent : Colors.redAccent,
            ),
            onPressed: isConnected ? disconnectCurrent : selectBluetoothDevice,
          ),
        ],
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            double maxHeight = constraints.maxHeight;

            return SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: maxHeight),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    // BARRA DE ESTADO
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      color: Colors.black26,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 4)),
                            onPressed: selectBluetoothDevice,
                            icon: const Icon(Icons.devices, size: 14),
                            label: const Text('Conectar BT',
                                style: TextStyle(fontSize: 11)),
                          ),
                          Expanded(
                            child: Text(
                              ' $connectedMac',
                              textAlign: TextAlign.end,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isConnected
                                    ? Colors.cyanAccent
                                    : Colors.white54,
                                fontSize: 11,
                                fontWeight: isConnected
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                    // VISUALIZADOR DINÁMICO (SUMO / LÍNEA)
                    Container(
                      height: maxHeight * 0.20,
                      margin: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: Colors.black45,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.white12),
                      ),
                      child: activeMode == 'SUMO'
                          ? CustomPaint(
                              painter: RadarPainter(
                                  angle: radarAngle, distance: radarDistance),
                              child: Container())
                          : activeMode == 'LINE'
                              ? _buildLineSensorsView()
                              : const Center(
                                  child: Text('MODO CONTROL MANUAL',
                                      style: TextStyle(
                                          color: Colors.white38,
                                          fontWeight: FontWeight.bold)),
                                ),
                    ),

                    // TERMINAL DE TELEMETRÍA
                    Container(
                      height: maxHeight * 0.15,
                      margin: const EdgeInsets.symmetric(horizontal: 8),
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                          color: Colors.black87,
                          borderRadius: BorderRadius.circular(8)),
                      child: Column(
                        children: [
                          const Row(
                            mainAxisAlignment: MainAxisAlignment.spaceAround,
                            children: [
                              Text('ENVIADO',
                                  style: TextStyle(
                                      color: Colors.cyanAccent,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 10)),
                              Text('RECIBIDO (ROBOT)',
                                  style: TextStyle(
                                      color: Colors.amberAccent,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 10)),
                            ],
                          ),
                          const Divider(color: Colors.white24, height: 6),
                          Expanded(
                            child: ListView.builder(
                              itemCount: terminalLogs.length,
                              itemBuilder: (context, index) {
                                return Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 1),
                                  child: Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceAround,
                                    children: [
                                      Text(terminalLogs[index]['sent'] ?? '',
                                          style: const TextStyle(
                                              color: Colors.white70,
                                              fontSize: 10)),
                                      Text(
                                          terminalLogs[index]['received'] ?? '',
                                          style: const TextStyle(
                                              color: Colors.amber,
                                              fontSize: 10)),
                                    ],
                                  ),
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),

                    // SELECCIÓN DE MODO
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2.0),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          _modeButton('RC', 'Manual', Icons.gamepad),
                          _modeButton('SUMO', 'Sumo', Icons.shield),
                          _modeButton('LINE', 'Seguidor', Icons.alt_route),
                        ],
                      ),
                    ),

                    // PANEL DE CONTROL (JOYSTICK / REJILLA 3X3)
                    SizedBox(
                      height: maxHeight * 0.42,
                      child: activeMode == 'RC'
                          ? Column(
                              children: [
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 4.0),
                                  child: SegmentedButton<bool>(
                                    segments: const [
                                      ButtonSegment(
                                          value: true,
                                          label: Text('Joystick'),
                                          icon: Icon(Icons.sports_esports,
                                              size: 16)),
                                      ButtonSegment(
                                          value: false,
                                          label: Text('Botones 3x3'),
                                          icon:
                                              Icon(Icons.grid_view, size: 16)),
                                    ],
                                    selected: {useJoystick},
                                    onSelectionChanged:
                                        (Set<bool> newSelection) {
                                      setState(() {
                                        useJoystick = newSelection.first;
                                      });
                                    },
                                    style: ButtonStyle(
                                      visualDensity: VisualDensity.compact,
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Center(
                                    child: useJoystick
                                        ? Padding(
                                            padding: const EdgeInsets.all(4.0),
                                            child: FittedBox(
                                              fit: BoxFit.scaleDown,
                                              child: Joystick(
                                                mode: JoystickMode.all,
                                                listener: _onJoystickUpdate,
                                                onStickDragEnd: () =>
                                                    sendCommand('S'),
                                              ),
                                            ),
                                          )
                                        : _buildButtonGridControl(),
                                  ),
                                ),
                              ],
                            )
                          : Center(
                              child: ElevatedButton.icon(
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.redAccent,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 30, vertical: 18),
                                  shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12)),
                                ),
                                onPressed: () => sendCommand('S'),
                                icon: const Icon(Icons.warning,
                                    color: Colors.white, size: 28),
                                label: const Text('PARO EMERGENCIA',
                                    style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                        color: Colors.white)),
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildButtonGridControl() {
    return Container(
      width: 220,
      height: 220,
      padding: const EdgeInsets.all(4),
      child: GridView.count(
        crossAxisCount: 3,
        mainAxisSpacing: 6,
        crossAxisSpacing: 6,
        physics: const NeverScrollableScrollPhysics(),
        children: [
          _dirButton('FL', Icons.north_west),
          _dirButton('F', Icons.north),
          _dirButton('FR', Icons.north_east),
          _dirButton('L', Icons.west),
          _dirButton('S', Icons.stop, isStop: true),
          _dirButton('R', Icons.east),
          _dirButton('BL', Icons.south_west),
          _dirButton('B', Icons.south),
          _dirButton('BR', Icons.south_east),
        ],
      ),
    );
  }

  Widget _dirButton(String cmd, IconData icon, {bool isStop = false}) {
    return GestureDetector(
      onTapDown: (_) => _startHoldCommand(cmd),
      onTapUp: (_) => _stopHoldCommand(isStop),
      onTapCancel: () => _stopHoldCommand(isStop),
      child: Container(
        decoration: BoxDecoration(
          color: isStop ? Colors.redAccent : Colors.cyan.withOpacity(0.2),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isStop ? Colors.red : Colors.cyanAccent,
            width: 1.5,
          ),
        ),
        child: Icon(
          icon,
          color: isStop ? Colors.white : Colors.cyanAccent,
          size: 26,
        ),
      ),
    );
  }

  Widget _buildLineSensorsView() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const Text('SENSORES INFRARROJOS (IR)',
            style: TextStyle(color: Colors.amberAccent, fontSize: 11)),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            _sensorIndicator('IZQ', irLeft),
            _sensorIndicator('CTR', irCenter),
            _sensorIndicator('DER', irRight),
          ],
        ),
      ],
    );
  }

  Widget _sensorIndicator(String label, bool active) {
    return Column(
      children: [
        CircleAvatar(
          radius: 18,
          backgroundColor: active ? Colors.greenAccent : Colors.grey[800],
          child: Icon(Icons.sensors,
              color: active ? Colors.black : Colors.white38, size: 16),
        ),
        const SizedBox(height: 4),
        Text(label, style: const TextStyle(fontSize: 10)),
      ],
    );
  }

  Widget _modeButton(String modeKey, String label, IconData icon) {
    bool isSelected = activeMode == modeKey;
    return ElevatedButton.icon(
      style: ElevatedButton.styleFrom(
        backgroundColor: isSelected ? Colors.cyanAccent : Colors.white10,
        foregroundColor: isSelected ? Colors.black : Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      ),
      onPressed: () {
        setState(() {
          activeMode = modeKey;
        });
        sendCommand(modeKey == 'RC'
            ? 'RC'
            : modeKey == 'SUMO'
                ? 'U'
                : 'L_MODE');
      },
      icon: Icon(icon, size: 15),
      label: Text(label, style: const TextStyle(fontSize: 11)),
    );
  }
}

class RadarPainter extends CustomPainter {
  final double angle;
  final double distance;

  RadarPainter({required this.angle, required this.distance});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height - 10);
    final radius = size.height - 15;

    final paintGrid = Paint()
      ..color = Colors.green.withOpacity(0.3)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;

    canvas.drawArc(Rect.fromCircle(center: center, radius: radius), pi, pi,
        false, paintGrid);
    canvas.drawArc(Rect.fromCircle(center: center, radius: radius * 0.66), pi,
        pi, false, paintGrid);
    canvas.drawArc(Rect.fromCircle(center: center, radius: radius * 0.33), pi,
        pi, false, paintGrid);

    final rad = angle * (pi / 180);
    final lineX = center.dx + radius * cos(rad - pi);
    final lineY = center.dy + radius * sin(rad - pi);

    final paintLine = Paint()
      ..color = Colors.greenAccent
      ..strokeWidth = 2.0;

    canvas.drawLine(center, Offset(lineX, lineY), paintLine);

    if (distance < 100) {
      final objRadius = (distance / 100) * radius;
      final objX = center.dx + objRadius * cos(rad - pi);
      final objY = center.dy + objRadius * sin(rad - pi);

      final paintTarget = Paint()..color = Colors.redAccent;
      canvas.drawCircle(Offset(objX, objY), 5.0, paintTarget);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => true;
}
