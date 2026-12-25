package org.meshtastic.meshclient

import android.content.Intent
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import org.meshtastic.meshclient.ui.AppThemeStore
import org.meshtastic.meshclient.ui.MeshClientApp
import org.meshtastic.meshclient.ui.MeshClientTheme

/**
 * Точка входа (этап 6): Compose UI поверх foreground-сервиса.
 *
 * BLE и сессия живут в [MeshtasticService] — Activity может быть
 * убита/пересоздана, соединение и история сохраняются.
 */
class MainActivity : ComponentActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Diagnostics.init(this)
        // Сохранённая тема (Настройки → Внешний вид) — до первой композиции
        AppThemeStore.load(this)

        // Foreground-сервис: BLE + сессия + уведомления.
        // Android 14 (API 34): startForeground(connectedDevice) бросает
        // SecurityException, если не выданы companion runtime-разрешения
        // (BLUETOOTH_CONNECT/SCAN) — на свежей установке диалог разрешений
        // появляется ПОСЛЕ старта сервиса, и тот падал в цикле
        // (START_STICKY перезапускал; ручной тест 25.12, Samsung M55 /
        // Android 14 — M32 / Android 13 проверки не делает, баг не
        // проявлялся). Поэтому: сервис стартует только при выданных
        // разрешениях; иначе — после выдачи (onRequestPermissionsResult
        // или onResume: например, выдача из системных настроек).
        if (blePermissionsGranted()) {
            startForegroundService(Intent(this, MeshtasticService::class.java))
        }
        requestNeededPermissions()

        setContent {
            MeshClientTheme(AppThemeStore.theme.value) {
                MeshClientApp()
            }
        }
        Diagnostics.log("MainActivity: onCreate (Compose UI)")
    }

    override fun onResume() {
        super.onResume()
        // Сервис мог не стартовать (разрешения выданы не были) или быть
        // убитым — при выданных разрешениях запускаем (идемпотентно:
        // повторный startForegroundService доставляет onStartCommand
        // живому сервису, второй экземпляр не создаётся)
        if (MeshtasticService.instance == null && blePermissionsGranted()) {
            startForegroundService(Intent(this, MeshtasticService::class.java))
        }
    }

    // MARK: Разрешения

    /**
     * BLE-разрешения для foreground-сервиса: API 31+ — BLUETOOTH_SCAN +
     * BLUETOOTH_CONNECT (runtime, без них FGS connectedDevice на Android 14+
     * не запускается и BLE не работает); API ≤ 30 — runtime-BLE-разрешений
     * нет (локация запрашивается отдельно в requestNeededPermissions).
     */
    private fun blePermissionsGranted(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        val granted = android.content.pm.PackageManager.PERMISSION_GRANTED
        return checkSelfPermission(android.Manifest.permission.BLUETOOTH_SCAN) == granted &&
            checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT) == granted
    }

    private fun requestNeededPermissions() {
        // Уведомления (API 33+)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = checkSelfPermission(
                android.Manifest.permission.POST_NOTIFICATIONS
            ) == android.content.pm.PackageManager.PERMISSION_GRANTED
            if (!granted) {
                requestPermissions(
                    arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 2
                )
            }
        }
        // BLE: scan/connect (API 31+) или location (API ≤ 30)
        val blePerms = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            blePerms += android.Manifest.permission.BLUETOOTH_SCAN
            blePerms += android.Manifest.permission.BLUETOOTH_CONNECT
        } else {
            blePerms += android.Manifest.permission.ACCESS_FINE_LOCATION
        }
        val allGranted = blePerms.all {
            checkSelfPermission(it) == android.content.pm.PackageManager.PERMISSION_GRANTED
        }
        if (!allGranted) {
            requestPermissions(blePerms.toTypedArray(), 1)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<String>, grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1) {
            val granted = grantResults.isNotEmpty() &&
                grantResults.all { it == android.content.pm.PackageManager.PERMISSION_GRANTED }
            Diagnostics.log("MainActivity: BLE-разрешения: ${if (granted) "выданы" else "НЕ выданы"}")
            if (granted) {
                if (MeshtasticService.instance == null) {
                    // Свежая установка: сервис не стартовал (разрешений не
                    // было) — запускаем теперь, BLE в его onCreate поднимется
                    // уже с выданными разрешениями
                    startForegroundService(Intent(this, MeshtasticService::class.java))
                } else {
                    // Сервис мог стартовать до выдачи разрешения — запускаем BLE заново
                    MeshtasticService.instance?.ble?.start()
                }
            }
        }
    }
}
