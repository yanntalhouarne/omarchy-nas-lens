import QtQuick

// Crisp monochrome/accent-tinted TrueNAS multi-bay NAS icon rendered via Canvas.
Item {
  id: root
  property color iconColor: "#e8edf6"
  property real strokeRatio: 0.095

  implicitWidth: 16
  implicitHeight: 16

  onIconColorChanged: canvas.requestPaint()
  onWidthChanged: canvas.requestPaint()
  onHeightChanged: canvas.requestPaint()

  Canvas {
    id: canvas
    anchors.fill: parent
    antialiasing: true
    renderTarget: Canvas.FramebufferObject

    onPaint: {
      var ctx = getContext("2d")
      ctx.reset()
      var w = width
      var h = height
      if (w <= 0 || h <= 0) return

      var s = Math.min(w, h)
      var ox = (w - s) * 0.5
      var oy = (h - s) * 0.5
      var lw = Math.max(1.25, s * root.strokeRatio)

      ctx.strokeStyle = root.iconColor
      ctx.fillStyle = root.iconColor
      ctx.lineWidth = lw
      ctx.lineCap = "round"
      ctx.lineJoin = "round"

      // Outer rounded NAS enclosure
      var x = ox + s * 0.14
      var y = oy + s * 0.12
      var rw = s * 0.72
      var rh = s * 0.76
      var r = s * 0.12

      ctx.beginPath()
      ctx.moveTo(x + r, y)
      ctx.lineTo(x + rw - r, y)
      ctx.quadraticCurveTo(x + rw, y, x + rw, y + r)
      ctx.lineTo(x + rw, y + rh - r)
      ctx.quadraticCurveTo(x + rw, y + rh, x + rw - r, y + rh)
      ctx.lineTo(x + r, y + rh)
      ctx.quadraticCurveTo(x, y + rh, x, y + rh - r)
      ctx.lineTo(x, y + r)
      ctx.quadraticCurveTo(x, y, x + r, y)
      ctx.closePath()
      ctx.stroke()

      // Two horizontal dividers creating 3 stacked drive bays
      var y1 = y + rh * 0.34
      var y2 = y + rh * 0.67
      ctx.beginPath()
      ctx.moveTo(x, y1)
      ctx.lineTo(x + rw, y1)
      ctx.moveTo(x, y2)
      ctx.lineTo(x + rw, y2)
      ctx.stroke()

      // Drive slot bars (left) and status LED dots (right) in each bay
      var centers = [y + rh * 0.17, y + rh * 0.505, y + rh * 0.835]
      var dotR = Math.max(0.95, s * 0.055)
      for (var i = 0; i < centers.length; i++) {
        var cy = centers[i]
        ctx.beginPath()
        ctx.moveTo(x + rw * 0.18, cy)
        ctx.lineTo(x + rw * 0.56, cy)
        ctx.stroke()

        ctx.beginPath()
        ctx.arc(x + rw * 0.78, cy, dotR, 0, Math.PI * 2)
        ctx.fill()
      }
    }
  }
}
