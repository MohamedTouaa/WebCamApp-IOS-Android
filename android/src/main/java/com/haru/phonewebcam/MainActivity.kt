package com.haru.phonewebcam

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.pm.PackageManager
import android.graphics.Rect
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.util.Range
import android.util.Size
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowManager
import android.widget.AdapterView
import android.widget.ArrayAdapter
import android.widget.SeekBar
import android.widget.Spinner
import android.widget.Switch
import android.widget.TextView
import java.io.DataInputStream
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.security.SecureRandom
import kotlin.concurrent.thread
import kotlin.math.min
import kotlin.math.roundToInt

private const val PORT = 27183 // must match receiver.py
private const val MIME = MediaFormat.MIMETYPE_VIDEO_AVC
private const val TAG = "PhoneWebcam"

/**
 * Camera -> hardware H.264 encoder -> localhost socket. The PC reaches that socket through
 * `adb forward` over the USB cable, so nothing touches Wi-Fi or the internet. Packets are
 * [4-byte big-endian length][Annex-B H.264], keyframes carry SPS/PPS so a decoder can join anytime.
 *
 * Wi-Fi mode (off by default) also listens on the local network and advertises itself over mDNS
 * (_phonewebcam._tcp) so receiver.py finds it. Network clients must first send the 6-digit code
 * shown in the app; the phone answers one byte, 1 = accepted, 0 = wrong code. USB clients arrive
 * from loopback and skip that handshake.
 */
class MainActivity : Activity() {
    private val manager by lazy { getSystemService(CAMERA_SERVICE) as CameraManager }
    private lateinit var preview: SurfaceView
    private lateinit var statusText: TextView
    private lateinit var cameraSpin: Spinner
    private lateinit var resSpin: Spinner
    private lateinit var fpsSpin: Spinner
    private lateinit var qualitySpin: Spinner
    private lateinit var zoom: SeekBar
    private lateinit var exposure: SeekBar
    private lateinit var focus: SeekBar
    private lateinit var torch: Switch
    private lateinit var wifiSwitch: Switch
    private lateinit var overlay: View
    private var cameraIds = listOf<String>()

    // Pipeline state, main thread only.
    private var gen = 0 // bumped by stop() so late camera callbacks know they're stale
    private val openCams = mutableSetOf<CameraDevice>() // until onClosed(); close() is async
    private var reopen = false // restart() is waiting for openCams to empty
    private var surfaceSize: Size? = null
    private var camera: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var request: CaptureRequest.Builder? = null
    private var chars: CameraCharacteristics? = null
    private var encoderSurface: Surface? = null
    private var streamInfo: String? = null

    // Shared with the encoder and server threads.
    private val encoderThread = HandlerThread("encoder").apply { start() }
    @Volatile private var encoder: MediaCodec? = null
    @Volatile private var server: ServerSocket? = null
    @Volatile private var client: Socket? = null
    @Volatile private var needKey = true
    @Volatile private var wifi = false
    @Volatile private var destroyed = false
    private val authLock = Any() // serializes network logins so guessing the code is slow
    private val prefs by lazy { getSharedPreferences("settings", MODE_PRIVATE) }
    private val code by lazy {
        prefs.getString("code", null) ?: "%06d".format(SecureRandom().nextInt(1_000_000))
            .also { prefs.edit().putString("code", it).apply() }
    }
    private var nsdListener: NsdManager.RegistrationListener? = null
    private var config = ByteArray(0) // SPS/PPS, encoder thread only

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)
        preview = findViewById(R.id.preview)
        statusText = findViewById(R.id.status)
        cameraSpin = findViewById(R.id.camera)
        resSpin = findViewById(R.id.resolution)
        fpsSpin = findViewById(R.id.fps)
        qualitySpin = findViewById(R.id.quality)
        zoom = findViewById(R.id.zoom)
        exposure = findViewById(R.id.exposure)
        focus = findViewById(R.id.focus)
        torch = findViewById(R.id.torch)
        wifiSwitch = findViewById(R.id.wifi)
        overlay = findViewById(R.id.overlay)

        cameraIds = manager.cameraIdList.filter { id ->
            manager.getCameraCharacteristics(id).get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)
                ?.contains(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_BACKWARD_COMPATIBLE) == true
        }
        cameraSpin.setup(cameraIds.map(::cameraLabel), 0)
        resSpin.setup(listOf("720p", "1080p", "4K"), 1)
        fpsSpin.setup(listOf("30 fps", "60 fps"), 0)
        qualitySpin.setup(listOf("Low", "Medium", "High"), 2)
        for (bar in listOf(zoom, exposure, focus)) bar.onChange()
        torch.setOnCheckedChangeListener { _, _ -> applyControls() }
        wifi = prefs.getBoolean("wifi", false)
        wifiSwitch.isChecked = wifi
        wifiSwitch.setOnCheckedChangeListener { _, on -> setWifi(on) }
        advertise()
        findViewById<View>(R.id.dim).setOnClickListener { setDim(true) }
        overlay.setOnClickListener { setDim(false) }

        preview.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {}
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                surfaceSize = Size(width, height)
                restart()
            }
            override fun surfaceDestroyed(holder: SurfaceHolder) {
                surfaceSize = null
                stop()
            }
        })

        thread(isDaemon = true, name = "server") { serve() }
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.CAMERA), 0)
        }
        status()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) = restart()

    override fun onDestroy() {
        destroyed = true
        stop()
        nsdListener?.let { l -> runCatching { (getSystemService(NSD_SERVICE) as NsdManager).unregisterService(l) } }
        runCatching { server?.close() }
        runCatching { client?.close() }
        encoderThread.quitSafely()
        super.onDestroy()
    }

    /** Rebuilds the whole pipeline; called whenever camera / resolution / fps / quality change. */
    private fun restart() {
        stop()
        // Most phones can't have front and back open at once, so opening the next camera before the
        // old one reports onClosed() fails or freezes. onClosed() calls back here instead.
        reopen = openCams.isNotEmpty()
        if (reopen) return
        val surface = surfaceSize ?: return
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            streamInfo = "Camera permission needed"
            return status()
        }
        val id = cameraIds.getOrNull(cameraSpin.selectedItemPosition) ?: return
        val c = manager.getCameraCharacteristics(id)
        val map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: return

        // The on-phone preview only needs to look fine on a small screen; 720p saves power.
        val previewSize = pick(map.getOutputSizes(SurfaceHolder::class.java), 1280)
        fitPreview(previewSize)
        if (surface != previewSize) {
            preview.holder.setFixedSize(previewSize.width, previewSize.height) // surfaceChanged() calls back here
            return
        }

        try {
            val wantFps = intArrayOf(30, 60)[fpsSpin.selectedItemPosition]
            val ranges = c.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)!!
            val fpsRange = ranges.filter { it.upper == wantFps }.maxByOrNull { it.lower }
                ?: ranges.filter { it.upper <= wantFps }.maxBy { it.upper * 1000 + it.lower }
            val fps = fpsRange.upper

            val codec = MediaCodec.createEncoderByType(MIME)
            encoder = codec
            val caps = codec.codecInfo.getCapabilitiesForType(MIME).videoCapabilities
            val size = pick(map.getOutputSizes(MediaCodec::class.java), intArrayOf(1280, 1920, 3840)[resSpin.selectedItemPosition]) {
                caps.areSizeAndRateSupported(it.width, it.height, fps.toDouble()) &&
                    map.getOutputMinFrameDuration(MediaCodec::class.java, it) <= 1_000_000_000L / fps
            }
            // Bits per pixel per frame. USB has bandwidth to spare, so "High" is the default.
            val bpp = floatArrayOf(0.08f, 0.15f, 0.25f)[qualitySpin.selectedItemPosition]
            val bitrate = caps.bitrateRange.clamp((size.width * size.height * fps * bpp).toInt())

            codec.setCallback(encoderCallback, Handler(encoderThread.looper))
            codec.configure(MediaFormat.createVideoFormat(MIME, size.width, size.height).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
                setInteger(MediaFormat.KEY_FRAME_RATE, fps)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
                setInteger(MediaFormat.KEY_PRIORITY, 0) // realtime
            }, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            val input = codec.createInputSurface().also { encoderSurface = it }
            codec.start()
            needKey = true
            openCamera(id, c, fpsRange, input, "${size.width}×${size.height} · $fps fps · ${bitrate / 1_000_000} Mbps")
        } catch (e: Exception) {
            Log.e(TAG, "start failed", e)
            fail("Couldn't start: ${e.message}")
        }
    }

    @SuppressLint("MissingPermission") // checked in restart()
    private fun openCamera(id: String, c: CameraCharacteristics, fpsRange: Range<Int>, input: Surface, info: String) {
        val myGen = gen
        manager.openCamera(id, object : CameraDevice.StateCallback() {
            override fun onOpened(d: CameraDevice) {
                openCams += d
                if (myGen != gen) {
                    d.close()
                    return
                }
                camera = d
                val targets = listOf(preview.holder.surface, input)
                try {
                    d.createCaptureSession(targets, object : CameraCaptureSession.StateCallback() {
                        override fun onConfigured(s: CameraCaptureSession) {
                            if (myGen != gen) return
                            session = s
                            chars = c
                            request = d.createCaptureRequest(CameraDevice.TEMPLATE_RECORD).apply {
                                targets.forEach { addTarget(it) }
                                set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, fpsRange)
                            }
                            streamInfo = info
                            applyControls()
                            status()
                        }
                        override fun onConfigureFailed(s: CameraCaptureSession) {
                            if (myGen == gen) fail("This camera can't do that — try a lower resolution or FPS")
                        }
                    }, null)
                } catch (e: Exception) {
                    fail("Camera error: ${e.message}")
                }
            }
            override fun onDisconnected(d: CameraDevice) {
                d.close()
                if (myGen == gen) fail("Camera taken by another app — change any setting to retry")
            }
            override fun onError(d: CameraDevice, error: Int) {
                d.close()
                if (myGen == gen) fail("Camera error $error")
            }
            override fun onClosed(d: CameraDevice) {
                openCams -= d
                if (reopen && openCams.isEmpty()) restart()
            }
        }, null)
    }

    private fun stop() {
        gen++
        session = null
        request = null
        chars = null
        streamInfo = null
        camera?.close()
        camera = null
        val e = encoder
        encoder = null // encoder callback ignores buffers from a codec that's no longer current
        e?.run { runCatching { stop() }; release() }
        encoderSurface?.release()
        encoderSurface = null
        status()
    }

    private fun fail(msg: String) {
        stop()
        streamInfo = msg
        status()
    }

    /** Live controls: no restart, just a new repeating request. */
    private fun applyControls() {
        val b = request ?: return
        val c = chars ?: return
        val s = session ?: return

        val z = zoom.progress / 100f
        val ratioRange = if (Build.VERSION.SDK_INT >= 30) c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE) else null
        if (ratioRange != null && Build.VERSION.SDK_INT >= 30) {
            b.set(CaptureRequest.CONTROL_ZOOM_RATIO, 1f + (ratioRange.upper - 1f) * z)
        } else {
            val a = c.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)!!
            val k = 1f + ((c.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f) - 1f) * z
            val w = (a.width() / k).toInt()
            val h = (a.height() / k).toInt()
            b.set(CaptureRequest.SCALER_CROP_REGION, Rect((a.width() - w) / 2, (a.height() - h) / 2, (a.width() + w) / 2, (a.height() + h) / 2))
        }

        c.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE)?.let { r ->
            b.set(CaptureRequest.CONTROL_AE_EXPOSURE_COMPENSATION, (r.lower + (r.upper - r.lower) * exposure.progress / 100f).roundToInt())
        }

        val minFocus = c.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE) ?: 0f // diopters; 0 = fixed focus
        if (focus.progress > 0 && minFocus > 0f) {
            b.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_OFF)
            b.set(CaptureRequest.LENS_FOCUS_DISTANCE, minFocus * (1f - focus.progress / 100f))
        } else if (c.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES)?.contains(CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO) == true) {
            b.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
        }

        b.set(CaptureRequest.FLASH_MODE, if (torch.isChecked) CaptureRequest.FLASH_MODE_TORCH else CaptureRequest.FLASH_MODE_OFF)
        runCatching { s.setRepeatingRequest(b.build(), null, null) }
    }

    private val encoderCallback = object : MediaCodec.Callback() {
        override fun onOutputBufferAvailable(c: MediaCodec, i: Int, info: MediaCodec.BufferInfo) {
            if (c !== encoder) return
            try {
                val data = ByteArray(info.size)
                c.getOutputBuffer(i)?.run { position(info.offset); get(data) }
                c.releaseOutputBuffer(i, false)
                when {
                    data.isEmpty() -> {}
                    (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0 -> config = data
                    else -> send(data, (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0)
                }
            } catch (e: IllegalStateException) {
                // codec released mid-callback by a restart
            }
        }
        override fun onInputBufferAvailable(c: MediaCodec, i: Int) {}
        override fun onOutputFormatChanged(c: MediaCodec, f: MediaFormat) {}
        override fun onError(c: MediaCodec, e: MediaCodec.CodecException) {
            Log.e(TAG, "encoder error", e)
        }
    }

    private fun send(frame: ByteArray, key: Boolean) {
        val s = client ?: return
        if (needKey && !key) return // a freshly (re)connected decoder must start on a keyframe
        needKey = false
        val payload = if (key) config + frame else frame
        try {
            s.getOutputStream().write(ByteBuffer.allocate(4 + payload.size).putInt(payload.size).put(payload).array())
        } catch (e: IOException) {
            runCatching { s.close() }
            if (client === s) {
                client = null
                runOnUiThread { status() }
            }
        }
    }

    /**
     * Loopback (USB through `adb forward`) always; the whole local network too while Wi-Fi mode is on.
     * Toggling Wi-Fi closes the socket, and this loop binds it again with the new address.
     */
    private fun serve() {
        while (!destroyed) {
            try {
                val ss = ServerSocket().apply {
                    reuseAddress = true
                    bind(if (wifi) InetSocketAddress(PORT) else InetSocketAddress(InetAddress.getLoopbackAddress(), PORT))
                }
                server = ss
                while (true) {
                    val s = ss.accept()
                    // Off the accept thread, so a slow network client can't hold up a USB one.
                    thread(isDaemon = true, name = "admit") { admit(s) }
                }
            } catch (e: IOException) {
                Log.i(TAG, "server socket closed", e)
            }
            Thread.sleep(200)
        }
    }

    private fun admit(s: Socket) {
        try {
            s.tcpNoDelay = true
            if (!s.inetAddress.isLoopbackAddress) {
                if (!wifi) return s.close()
                synchronized(authLock) {
                    s.soTimeout = 3000
                    val got = ByteArray(6)
                    DataInputStream(s.getInputStream()).readFully(got)
                    val ok = String(got, Charsets.US_ASCII) == code
                    s.getOutputStream().write(if (ok) 1 else 0)
                    if (!ok) {
                        s.close()
                        Thread.sleep(2000)
                        return
                    }
                    s.soTimeout = 0
                }
            }
        } catch (e: IOException) {
            runCatching { s.close() }
            return
        }
        synchronized(this) {
            client?.let { runCatching { it.close() } }
            needKey = true
            client = s
        }
        runOnUiThread {
            runCatching { encoder?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) }) }
            status()
        }
    }

    private fun setWifi(on: Boolean) {
        wifi = on
        prefs.edit().putBoolean("wifi", on).apply()
        runCatching { server?.close() } // serve() binds again on the new address
        if (!on) client?.takeIf { !it.inetAddress.isLoopbackAddress }?.let { runCatching { it.close() } }
        advertise()
        status()
    }

    /** mDNS / DNS-SD, so receiver.py finds the phone without typing an IP address. */
    private fun advertise() {
        val nsd = getSystemService(NSD_SERVICE) as NsdManager
        nsdListener?.let { runCatching { nsd.unregisterService(it) } }
        nsdListener = null
        if (!wifi) return
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {}
            override fun onRegistrationFailed(info: NsdServiceInfo, error: Int) {
                Log.w(TAG, "mDNS register failed $error")
            }
            override fun onServiceUnregistered(info: NsdServiceInfo) {}
            override fun onUnregistrationFailed(info: NsdServiceInfo, error: Int) {}
        }
        val info = NsdServiceInfo().apply {
            serviceName = "Phone Webcam (${Build.MODEL})"
            serviceType = "_phonewebcam._tcp"
            port = PORT
        }
        runCatching { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener) }
            .onSuccess { nsdListener = listener }
    }

    private fun wifiAddress(): String? = runCatching {
        NetworkInterface.getNetworkInterfaces().toList()
            .filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }
            .firstOrNull { it is Inet4Address && it.isSiteLocalAddress }?.hostAddress
    }.getOrNull()

    private fun status() {
        val c = client
        val link = when {
            c == null -> if (wifi) "Run receiver.py on the PC (USB or Wi-Fi)" else "Plug in USB and run receiver.py on the PC"
            c.inetAddress.isLoopbackAddress -> "● PC connected by USB"
            else -> "● PC connected by Wi-Fi"
        }
        val net = if (wifi) "\nWi-Fi: ${wifiAddress() ?: "not connected"} · code $code" else ""
        statusText.text = "${streamInfo ?: "Starting camera…"}\n$link$net"
    }

    private fun setDim(on: Boolean) {
        overlay.visibility = if (on) View.VISIBLE else View.GONE
        window.attributes = window.attributes.apply {
            screenBrightness = if (on) 0.01f else WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
        }
    }

    private fun fitPreview(s: Size) {
        val box = preview.parent as View
        if (box.width == 0) return
        val k = min(box.width.toFloat() / s.width, box.height.toFloat() / s.height)
        preview.layoutParams = preview.layoutParams.apply {
            width = (s.width * k).toInt()
            height = (s.height * k).toInt()
        }
    }

    /** Largest 16:9 size no wider than [maxW] that passes [ok]; else the largest that fits at all. */
    private fun pick(sizes: Array<Size>, maxW: Int, ok: (Size) -> Boolean = { true }): Size =
        sizes.filter { it.width * 9 == it.height * 16 && it.width <= maxW && ok(it) }.maxByOrNull { it.width }
            ?: sizes.filter { it.width <= maxW && ok(it) }.maxByOrNull { it.width * it.height }
            ?: sizes.minBy { it.width * it.height }

    private fun cameraLabel(id: String): String {
        val c = manager.getCameraCharacteristics(id)
        val side = when (c.get(CameraCharacteristics.LENS_FACING)) {
            CameraCharacteristics.LENS_FACING_FRONT -> "Front"
            CameraCharacteristics.LENS_FACING_BACK -> "Back"
            else -> "External"
        }
        // Focal length tells main / ultrawide / tele apart on phones that expose them separately.
        val mm = c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.firstOrNull()
        return if (mm == null) "$side $id" else "$side $id · %.1f mm".format(mm)
    }

    private fun Spinner.setup(items: List<String>, selected: Int) {
        adapter = ArrayAdapter(context, android.R.layout.simple_spinner_dropdown_item, items)
        setSelection(selected)
        onItemSelectedListener = object : AdapterView.OnItemSelectedListener {
            override fun onItemSelected(parent: AdapterView<*>?, view: View?, pos: Int, id: Long) = restart()
            override fun onNothingSelected(parent: AdapterView<*>?) {}
        }
    }

    private fun SeekBar.onChange() = setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
        override fun onProgressChanged(bar: SeekBar?, progress: Int, fromUser: Boolean) = applyControls()
        override fun onStartTrackingTouch(bar: SeekBar?) {}
        override fun onStopTrackingTouch(bar: SeekBar?) {}
    })
}
