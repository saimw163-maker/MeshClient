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

        // Foreground-сервис: BLE + сессия + уведомления
        startForegroundService(Intent(this, MeshtasticService::class.java))
        requestNeededPermissions()

        setContent {
            MeshClientTheme(AppThemeStore.theme.value) {
                MeshClientApp()
            }
        }
        Diagnostics.log("MainActivity: onCreate (Compose UI)")
    }

    // MARK: Разрешения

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
                // Сервис мог стартовать до выдачи разрешения — запускаем BLE заново
                MeshtasticService.instance?.ble?.start()
            }
        }
    }
}
