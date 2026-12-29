package org.meshtastic.meshclient

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import org.meshtastic.meshclient.ui.AppThemeStore
import org.meshtastic.meshclient.ui.LanguageStore
import org.meshtastic.meshclient.ui.MeshClientApp
import org.meshtastic.meshclient.ui.MeshClientTheme

/**
 * Точка входа (этап 6): Compose UI поверх foreground-сервиса.
 *
 * BLE и сессия живут в [MeshtasticService] — Activity может быть
 * убита/пересоздана, соединение и история сохраняются.
 */
class MainActivity : ComponentActivity() {

    // Локализация (0.16.0 §3): обёртка контекста с выбранным языком
    // (LanguageStore); "" (системный) — как есть. Применняется до первой
    // композиции (stringResource резолвится из ресурсов контекста).
    override fun attachBaseContext(newBase: Context) {
        super.attachBaseContext(LanguageStore.wrap(newBase))
    }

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
        // Android 14). Поэтому: сервис стартует только при выданных
        // разрешениях; иначе — после выдачи (onRequestPermissionsResult
        // или onResume: например, выдача из системных настроек).
        // 0.15.1 (находка 29.12, Samsung M55 / Android 16): запрос
        // разрешений — ОДИН requestPermissions на все (уведомления + BLE);
        // два последовательных вызова в onCreate — гонка: второй диалог
        // мог быть отброшен системой (POST_NOTIFICATIONS выдан, BLE-диалог
        // не появился → вечный экран «Запуск BLE-сервиса...»). На M32 /
        // Android 13 баг не проявлялся: разрешения оставались от прошлых
        // установок. При невыданных разрешениях экран загрузки показывает
        // восстановление с кнопкой «Открыть настройки» (Navigation.kt).
        if (blePermissionsGranted(this)) {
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
        if (MeshtasticService.instance == null && blePermissionsGranted(this)) {
            startForegroundService(Intent(this, MeshtasticService::class.java))
        }
    }

    // MARK: Разрешения

    private fun requestNeededPermissions() {
        // 0.15.1: ОДИН requestPermissions на все разрешения (уведомления +
        // BLE) — система сама упорядочивает диалоги одного запроса. Раньше
        // было два последовательных вызова (сначала уведомления, потом BLE)
        // — гонка: второй диалог мог быть отброшен (находка 29.12,
        // Samsung M55 / Android 16 — см. onCreate). Запрашиваем только
        // невыданные; requestCode=1 (уведомления — в срезе колбэка)
        val perms = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            perms += android.Manifest.permission.POST_NOTIFICATIONS
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            perms += android.Manifest.permission.BLUETOOTH_SCAN
            perms += android.Manifest.permission.BLUETOOTH_CONNECT
        } else {
            perms += android.Manifest.permission.ACCESS_FINE_LOCATION
        }
        val granted = android.content.pm.PackageManager.PERMISSION_GRANTED
        val needed = perms.filter { checkSelfPermission(it) != granted }
        if (needed.isNotEmpty()) {
            requestPermissions(needed.toTypedArray(), 1)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<String>, grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != 1) return
        // Срез результата по BLE-разрешениям: уведомления могут быть
        // отклонены — сервис от них не зависит, стартуем по BLE-гейту
        val bleSet = setOf(
            android.Manifest.permission.BLUETOOTH_SCAN,
            android.Manifest.permission.BLUETOOTH_CONNECT,
            android.Manifest.permission.ACCESS_FINE_LOCATION,
        )
        val bleIdx = permissions.indices.filter { permissions[it] in bleSet }
        val bleGranted = bleIdx.isNotEmpty() && bleIdx.all {
            grantResults[it] == android.content.pm.PackageManager.PERMISSION_GRANTED
        }
        Diagnostics.log("MainActivity: BLE-разрешения: ${if (bleGranted) "выданы" else "НЕ выданы"}")
        if (bleGranted) {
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

// MARK: Общие хелперы разрешений (MainActivity + экран загрузки Navigation.kt)

/**
 * BLE-разрешения для foreground-сервиса (общий гейт — MainActivity и экран
 * загрузки): API 31+ — BLUETOOTH_SCAN + BLUETOOTH_CONNECT (runtime; без них
 * FGS connectedDevice на Android 14+ не запускается и BLE не работает);
 * API ≤ 30 — runtime-BLE-разрешений нет (локация запрашивается отдельно).
 */
internal fun blePermissionsGranted(context: Context): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
    val granted = android.content.pm.PackageManager.PERMISSION_GRANTED
    return context.checkSelfPermission(android.Manifest.permission.BLUETOOTH_SCAN) == granted &&
        context.checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT) == granted
}

/** Открыть системные настройки приложения — путь восстановления при
 *  отклонённом диалоге разрешений (экран загрузки 0.15.1) */
internal fun openAppSettings(context: Context) {
    context.startActivity(Intent(
        android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        Uri.parse("package:${context.packageName}"),
    ))
}
