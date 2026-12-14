import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:esc_pos_utils_plus/esc_pos_utils_plus.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:intl/intl.dart';
import '../data/db_types.dart';
import '../utils/constants.dart';

class ThermalReceiptBuilder {
  static final DateFormat _dtFmt = DateFormat('dd MMM yyyy, hh:mm a');
  static final NumberFormat _currFmt = NumberFormat.currency(
    locale: 'en_IN',
    symbol: '₹',
    decimalDigits: 2,
  );

  static String _fmt(double v) => _currFmt.format(v);

  static const int _rasterBandHeight = 64;

  /// Builds ESC/POS bytes for an order receipt using canvas raster bitmap
  /// to support Gujarati, Indic scripts, and Unicode without printer encoding errors.
  static Future<List<int>> buildOrderReceipt({
    required Order order,
    required List<OrderItem> items,
    required BusinessSetting business,
    required TaxSetting taxSettings,
    bool is80mm = false,
  }) async {
    final chunks = await buildOrderReceiptChunks(
      order: order,
      items: items,
      business: business,
      taxSettings: taxSettings,
      is80mm: is80mm,
    );
    return chunks.expand((c) => c).toList();
  }

  /// Builds chunked ESC/POS byte commands for an order receipt.
  ///
  /// Each raster band is at most [_rasterBandHeight] pixels tall so printers
  /// with small receive buffers or `GS v 0` height limits do not overflow and
  /// print garbage.
  static Future<List<List<int>>> buildOrderReceiptChunks({
    required Order order,
    required List<OrderItem> items,
    required BusinessSetting business,
    required TaxSetting taxSettings,
    bool is80mm = false,
  }) async {
    final profile = await CapabilityProfile.load();
    final paperSize = is80mm ? PaperSize.mm80 : PaperSize.mm58;
    final generator = Generator(paperSize, profile);

    final receiptImage = await _renderOrderReceiptToImage(
      order: order,
      items: items,
      business: business,
      taxSettings: taxSettings,
      is80mm: is80mm,
    );

    return _buildReceiptChunksFromImage(generator, receiptImage);
  }

  /// Builds ESC/POS bytes for a test receipt
  static Future<List<int>> buildTestReceipt({
    required BusinessSetting business,
    bool is80mm = false,
  }) async {
    final chunks = await buildTestReceiptChunks(
      business: business,
      is80mm: is80mm,
    );
    return chunks.expand((c) => c).toList();
  }

  /// Builds chunked ESC/POS byte commands for a test receipt.
  static Future<List<List<int>>> buildTestReceiptChunks({
    required BusinessSetting business,
    bool is80mm = false,
  }) async {
    final profile = await CapabilityProfile.load();
    final paperSize = is80mm ? PaperSize.mm80 : PaperSize.mm58;
    final generator = Generator(paperSize, profile);

    final testImage = await _renderTestReceiptToImage(
      business: business,
      is80mm: is80mm,
    );

    return _buildReceiptChunksFromImage(generator, testImage);
  }

  /// Splits [image] into horizontal `GS v 0` raster bands of at most
  /// [_rasterBandHeight] rows wrapped with `ESC 3 0` / `ESC 2` line-spacing
  /// commands so chunked Bluetooth writes do not introduce blank line gaps.
  @visibleForTesting
  static List<List<int>> buildRasterChunksFromImage(
    Generator generator,
    img.Image? image,
  ) =>
      _buildReceiptChunksFromImage(generator, image);

  static List<List<int>> _buildReceiptChunksFromImage(
    Generator generator,
    img.Image? image,
  ) {
    final List<List<int>> chunks = [];

    // Initialize printer and set 0-dot line spacing (ESC 3 0) so any '\n'
    // prepended by PrintBluetoothThermal.writeBytes between bands feeds 0 dots.
    final List<int> header = [
      ...generator.reset(),
      27, 51, 0, // ESC 3 0
    ];

    if (image != null && image.height > 0 && image.width > 0) {
      for (int y = 0; y < image.height; y += _rasterBandHeight) {
        final int bandH = (y + _rasterBandHeight <= image.height)
            ? _rasterBandHeight
            : (image.height - y);
        final img.Image band = img.copyCrop(
          image,
          x: 0,
          y: y,
          width: image.width,
          height: bandH,
        );
        final bandBytes = generator.imageRaster(band);
        if (chunks.isEmpty) {
          chunks.add([...header, ...bandBytes]);
        } else {
          chunks.add(bandBytes);
        }
      }
    } else {
      chunks.add(header);
    }

    // Restore default line spacing (ESC 2), feed & cut
    chunks.add([
      27, 50, // ESC 2
      ...generator.feed(1),
      ...generator.cut(),
    ]);

    return chunks;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // CANVAS RENDERER FOR ORDER RECEIPT
  // ═══════════════════════════════════════════════════════════════════════════

  static Future<img.Image?> _renderOrderReceiptToImage({
    required Order order,
    required List<OrderItem> items,
    required BusinessSetting business,
    required TaxSetting taxSettings,
    required bool is80mm,
  }) async {
    final double canvasWidth = is80mm ? 576.0 : 384.0;
    final double padding = is80mm ? 10.0 : 5.0;
    final double contentWidth = canvasWidth - (padding * 2);

    // Pass 1: Measure total height
    final double totalHeight = _paintOrderReceipt(
      canvas: null,
      canvasWidth: canvasWidth,
      contentWidth: contentWidth,
      padding: padding,
      order: order,
      items: items,
      business: business,
      taxSettings: taxSettings,
      is80mm: is80mm,
    );

    // Pass 2: Draw on canvas
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(
      recorder,
      Rect.fromLTWH(0, 0, canvasWidth, totalHeight),
    );

    // White background
    final bgPaint = Paint()..color = const Color(0xFFFFFFFF);
    canvas.drawRect(
      Rect.fromLTWH(0, 0, canvasWidth, totalHeight),
      bgPaint,
    );

    // Render contents
    _paintOrderReceipt(
      canvas: canvas,
      canvasWidth: canvasWidth,
      contentWidth: contentWidth,
      padding: padding,
      order: order,
      items: items,
      business: business,
      taxSettings: taxSettings,
      is80mm: is80mm,
    );

    final picture = recorder.endRecording();
    final uiImage = await picture.toImage(
      canvasWidth.toInt(),
      totalHeight.ceil(),
    );

    final ByteData? byteData =
        await uiImage.toByteData(format: ui.ImageByteFormat.png);
    if (byteData == null) return null;

    final Uint8List pngBytes = byteData.buffer.asUint8List();
    return img.decodePng(pngBytes);
  }

  static double _paintOrderReceipt({
    required Canvas? canvas,
    required double canvasWidth,
    required double contentWidth,
    required double padding,
    required Order order,
    required List<OrderItem> items,
    required BusinessSetting business,
    required TaxSetting taxSettings,
    required bool is80mm,
  }) {
    double y = 4.0;

    final bName = business.businessName.isNotEmpty
        ? business.businessName
        : AppConstants.appName;

    // ── 1. BUSINESS HEADER ──
    final bNameTp = _createTextPainter(
      text: bName.toUpperCase(),
      fontSize: 39.0,
      bold: true,
      align: TextAlign.center,
      maxWidth: contentWidth,
    );
    if (canvas != null) {
      bNameTp.paint(
        canvas,
        Offset(padding + (contentWidth - bNameTp.width) / 2, y),
      );
    }
    y += bNameTp.height + 4;

    if (business.phone.isNotEmpty) {
      final phoneTp = _createTextPainter(
        text: 'Ph: ${business.phone}',
        fontSize: 23.5,
        align: TextAlign.center,
        maxWidth: contentWidth,
      );
      if (canvas != null) {
        phoneTp.paint(
          canvas,
          Offset(padding + (contentWidth - phoneTp.width) / 2, y),
        );
      }
      y += phoneTp.height + 3;
    }

    if (business.address.isNotEmpty) {
      final addrTp = _createTextPainter(
        text: business.address,
        fontSize: 22.5,
        align: TextAlign.center,
        maxWidth: contentWidth,
      );
      if (canvas != null) {
        addrTp.paint(
          canvas,
          Offset(padding + (contentWidth - addrTp.width) / 2, y),
        );
      }
      y += addrTp.height + 3;
    }

    if (business.gstId.isNotEmpty) {
      final gstTp = _createTextPainter(
        text: 'GSTIN: ${business.gstId}',
        fontSize: 22.5,
        bold: true,
        align: TextAlign.center,
        maxWidth: contentWidth,
      );
      if (canvas != null) {
        gstTp.paint(
          canvas,
          Offset(padding + (contentWidth - gstTp.width) / 2, y),
        );
      }
      y += gstTp.height + 3;
    }

    if (order.isParcel) {
      y += 4;
      final parcelTp = _createTextPainter(
        text: '*** PARCEL ***',
        fontSize: 34.0,
        bold: true,
        align: TextAlign.center,
        maxWidth: contentWidth,
      );
      if (canvas != null) {
        parcelTp.paint(
          canvas,
          Offset(padding + (contentWidth - parcelTp.width) / 2, y),
        );
      }
      y += parcelTp.height + 4;
    }

    // Double divider
    y += 3;
    y = _drawDivider(canvas, padding, y, contentWidth, isDouble: true);
    y += 4;

    // ── 2. ORDER DETAILS ──
    final orderNumTp = _createTextPainter(
      text: 'Order: #${order.orderNumber}',
      fontSize: 25.0,
      bold: true,
      maxWidth: contentWidth,
    );
    if (canvas != null) {
      orderNumTp.paint(canvas, Offset(padding, y));
    }
    y += orderNumTp.height + 3;

    final dateTp = _createTextPainter(
      text: 'Date: ${_dtFmt.format(order.createdAt)}',
      fontSize: 21.0,
      bold: true,
      maxWidth: contentWidth,
    );
    if (canvas != null) {
      dateTp.paint(canvas, Offset(padding, y));
    }
    y += dateTp.height + 3;

    final String custPhoneText =
        (order.customerPhone != null && order.customerPhone!.isNotEmpty)
            ? 'Ph: ${order.customerPhone}'
            : '';

    final bool isStaff = order.orderSource == AppConstants.sourceStaff ||
        order.orderSource.toLowerCase() == 'staff';

    // Only print source if Staff is selected, to save paper
    if (isStaff) {
      y = _drawRow(
        canvas: canvas,
        padding: padding,
        y: y,
        contentWidth: contentWidth,
        leftText: 'Source: Staff',
        rightText: custPhoneText,
        fontSize: 23.0,
      );
    } else if (custPhoneText.isNotEmpty) {
      final phoneTp = _createTextPainter(
        text: custPhoneText,
        fontSize: 23.0,
        maxWidth: contentWidth,
      );
      if (canvas != null) {
        phoneTp.paint(canvas, Offset(padding, y));
      }
      y += phoneTp.height + 3;
    }

    if (order.deliveryAppOrderId != null &&
        order.deliveryAppOrderId!.isNotEmpty) {
      final appOrderTp = _createTextPainter(
        text: 'App Order ID: ${order.deliveryAppOrderId}',
        fontSize: 23.0,
        maxWidth: contentWidth,
      );
      if (canvas != null) {
        appOrderTp.paint(canvas, Offset(padding, y));
      }
      y += appOrderTp.height + 3;
    }

    if (order.deliveryAddress != null && order.deliveryAddress!.isNotEmpty) {
      final addrTp = _createTextPainter(
        text: 'Address: ${order.deliveryAddress}',
        fontSize: 21.5,
        maxWidth: contentWidth,
      );
      if (canvas != null) {
        addrTp.paint(canvas, Offset(padding, y));
      }
      y += addrTp.height + 3;
    }

    // Divider
    y += 3;
    y = _drawDivider(canvas, padding, y, contentWidth);
    y += 4;

    // ── 3. ITEMS TABLE HEADER ──
    final double itemColWidth =
        is80mm ? contentWidth * 0.44 : contentWidth * 0.42;
    final double qtyColWidth =
        is80mm ? contentWidth * 0.14 : contentWidth * 0.13;
    final double priceColWidth =
        is80mm ? contentWidth * 0.21 : contentWidth * 0.225;
    final double totalColWidth =
        is80mm ? contentWidth * 0.21 : contentWidth * 0.225;

    const headerFontSize = 24.0;

    final headerItemTp = _createTextPainter(
      text: 'Item',
      fontSize: headerFontSize,
      bold: true,
      maxWidth: itemColWidth,
    );
    final headerQtyTp = _createTextPainter(
      text: 'Qty',
      fontSize: headerFontSize,
      bold: true,
      align: TextAlign.center,
      maxWidth: qtyColWidth,
    );
    final headerPriceTp = _createTextPainter(
      text: 'Rate',
      fontSize: headerFontSize,
      bold: true,
      align: TextAlign.right,
      maxWidth: priceColWidth,
    );
    final headerTotalTp = _createTextPainter(
      text: 'TOTAL',
      fontSize: headerFontSize,
      bold: true,
      align: TextAlign.right,
      maxWidth: totalColWidth,
    );

    if (canvas != null) {
      double curX = padding;
      headerItemTp.paint(canvas, Offset(curX, y));
      curX += itemColWidth;
      headerQtyTp.paint(
        canvas,
        Offset(curX + (qtyColWidth - headerQtyTp.width) / 2, y),
      );
      curX += qtyColWidth;
      headerPriceTp.paint(
        canvas,
        Offset(curX + (priceColWidth - headerPriceTp.width), y),
      );
      curX += priceColWidth;
      headerTotalTp.paint(
        canvas,
        Offset(curX + (totalColWidth - headerTotalTp.width), y),
      );
    }
    y += headerItemTp.height + 3;

    y = _drawDivider(canvas, padding, y, contentWidth);
    y += 4;

    // ── 4. ITEMS LIST ──
    const itemFontSize = 23.5;

    for (final item in items) {
      final lineTotalStr = _fmt(item.quantity * item.priceAtOrder);

      final itemTp = _createTextPainter(
        text: item.itemName,
        fontSize: itemFontSize,
        bold: true,
        maxWidth: itemColWidth - 4,
      );
      final qtyTp = _createTextPainter(
        text: '${item.quantity}',
        fontSize: itemFontSize,
        align: TextAlign.center,
        maxWidth: qtyColWidth,
      );
      final priceTp = _createTextPainter(
        text: _fmt(item.priceAtOrder),
        fontSize: itemFontSize,
        align: TextAlign.right,
        maxWidth: priceColWidth,
      );
      final totalTp = _createTextPainter(
        text: lineTotalStr,
        fontSize: itemFontSize,
        bold: true,
        align: TextAlign.right,
        maxWidth: totalColWidth,
      );

      final double rowHeight = [
        itemTp.height,
        qtyTp.height,
        priceTp.height,
        totalTp.height,
      ].reduce((a, b) => a > b ? a : b);

      if (canvas != null) {
        double curX = padding;
        itemTp.paint(canvas, Offset(curX, y));
        curX += itemColWidth;
        qtyTp.paint(
          canvas,
          Offset(curX + (qtyColWidth - qtyTp.width) / 2, y),
        );
        curX += qtyColWidth;
        priceTp.paint(
          canvas,
          Offset(curX + (priceColWidth - priceTp.width), y),
        );
        curX += priceColWidth;
        totalTp.paint(
          canvas,
          Offset(curX + (totalColWidth - totalTp.width), y),
        );
      }
      y += rowHeight + 3;

      if (item.specialInstructions.isNotEmpty) {
        final noteTp = _createTextPainter(
          text: ' * ${item.specialInstructions}',
          fontSize: 19.5,
          italic: true,
          maxWidth: contentWidth - 8,
        );
        if (canvas != null) {
          noteTp.paint(canvas, Offset(padding + 8, y));
        }
        y += noteTp.height + 2;
      }
    }

    y += 2;
    y = _drawDivider(canvas, padding, y, contentWidth);
    y += 4;

    // ── 5. BILLING SUMMARY ──
    const summaryFontSize = 23.5;

    // Tax Information (SGST & CGST / IGST)
    if (taxSettings.taxEnabled || order.taxAmount > 0) {
      if (taxSettings.taxMode == AppConstants.taxModeSplit ||
          order.sgstAmount > 0 ||
          order.cgstAmount > 0) {
        final sgstPct = taxSettings.sgstPct > 0 ? taxSettings.sgstPct : 2.5;
        final cgstPct = taxSettings.cgstPct > 0 ? taxSettings.cgstPct : 2.5;
        final sgstVal = order.sgstAmount > 0
            ? order.sgstAmount
            : (order.taxAmount > 0 ? order.taxAmount / 2 : 0.0);
        final cgstVal = order.cgstAmount > 0
            ? order.cgstAmount
            : (order.taxAmount > 0 ? order.taxAmount / 2 : 0.0);
        y = _drawRow(
          canvas: canvas,
          padding: padding,
          y: y,
          contentWidth: contentWidth,
          leftText: 'SGST ($sgstPct%)',
          rightText: _fmt(sgstVal),
          fontSize: summaryFontSize,
        );
        y = _drawRow(
          canvas: canvas,
          padding: padding,
          y: y,
          contentWidth: contentWidth,
          leftText: 'CGST ($cgstPct%)',
          rightText: _fmt(cgstVal),
          fontSize: summaryFontSize,
        );
      } else {
        final gstPct = taxSettings.igstPct > 0 ? taxSettings.igstPct : 5.0;
        y = _drawRow(
          canvas: canvas,
          padding: padding,
          y: y,
          contentWidth: contentWidth,
          leftText: 'GST ($gstPct%)',
          rightText: _fmt(order.taxAmount),
          fontSize: summaryFontSize,
        );
      }
    }

    if (order.discountAmount > 0) {
      y = _drawRow(
        canvas: canvas,
        padding: padding,
        y: y,
        contentWidth: contentWidth,
        leftText: 'Discount',
        rightText: '-${_fmt(order.discountAmount)}',
        fontSize: summaryFontSize,
      );
    }

    if (order.deliveryFee > 0) {
      y = _drawRow(
        canvas: canvas,
        padding: padding,
        y: y,
        contentWidth: contentWidth,
        leftText: 'Delivery Fee',
        rightText: _fmt(order.deliveryFee),
        fontSize: summaryFontSize,
      );
    }

    y += 3;
    y = _drawDivider(canvas, padding, y, contentWidth, isDouble: true);
    y += 4;

    // TOTAL AMOUNT (Large & Bold)
    final double totalToDisplay =
        order.finalTotal > 0 ? order.finalTotal : order.grossAmount;

    y = _drawRow(
      canvas: canvas,
      padding: padding,
      y: y,
      contentWidth: contentWidth,
      leftText: 'TOTAL AMOUNT:',
      rightText: _fmt(totalToDisplay),
      fontSize: 24.0,
      leftBold: true,
      rightBold: true,
    );

    final isDelivery = order.orderSource != AppConstants.sourceOffline &&
        order.orderSource != AppConstants.sourceStaff;

    final String paymentText = isDelivery
        ? 'Status: PAID (via ${_sourceDisplay(order)})'
        : 'Payment: ${order.paymentMethod.toUpperCase()} (${order.paymentStatus})';

    final payTp = _createTextPainter(
      text: paymentText,
      fontSize: 22.5,
      bold: true,
      align: TextAlign.center,
      maxWidth: contentWidth,
    );
    if (canvas != null) {
      payTp.paint(
        canvas,
        Offset(padding + (contentWidth - payTp.width) / 2, y),
      );
    }
    y += payTp.height + 4;

    y += 3;
    y = _drawDivider(canvas, padding, y, contentWidth);
    y += 5;

    // ── 6. FOOTER ──
    final thankTp = _createTextPainter(
      text: 'Thank you for your order!',
      fontSize: 24.0,
      bold: true,
      align: TextAlign.center,
      maxWidth: contentWidth,
    );
    if (canvas != null) {
      thankTp.paint(
        canvas,
        Offset(padding + (contentWidth - thankTp.width) / 2, y),
      );
    }
    y += thankTp.height + 4; // bottom margin

    return y;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // CANVAS RENDERER FOR TEST RECEIPT
  // ═══════════════════════════════════════════════════════════════════════════

  static Future<img.Image?> _renderTestReceiptToImage({
    required BusinessSetting business,
    required bool is80mm,
  }) async {
    final double canvasWidth = is80mm ? 576.0 : 384.0;
    final double padding = is80mm ? 10.0 : 5.0;
    final double contentWidth = canvasWidth - (padding * 2);

    final double totalHeight = _paintTestReceipt(
      canvas: null,
      canvasWidth: canvasWidth,
      contentWidth: contentWidth,
      padding: padding,
      business: business,
      is80mm: is80mm,
    );

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(
      recorder,
      Rect.fromLTWH(0, 0, canvasWidth, totalHeight),
    );

    final bgPaint = Paint()..color = const Color(0xFFFFFFFF);
    canvas.drawRect(
      Rect.fromLTWH(0, 0, canvasWidth, totalHeight),
      bgPaint,
    );

    _paintTestReceipt(
      canvas: canvas,
      canvasWidth: canvasWidth,
      contentWidth: contentWidth,
      padding: padding,
      business: business,
      is80mm: is80mm,
    );

    final picture = recorder.endRecording();
    final uiImage = await picture.toImage(
      canvasWidth.toInt(),
      totalHeight.ceil(),
    );

    final ByteData? byteData =
        await uiImage.toByteData(format: ui.ImageByteFormat.png);
    if (byteData == null) return null;

    final Uint8List pngBytes = byteData.buffer.asUint8List();
    return img.decodePng(pngBytes);
  }

  static double _paintTestReceipt({
    required Canvas? canvas,
    required double canvasWidth,
    required double contentWidth,
    required double padding,
    required BusinessSetting business,
    required bool is80mm,
  }) {
    double y = 4.0;

    final bName = business.businessName.isNotEmpty
        ? business.businessName
        : AppConstants.appName;

    final bNameTp = _createTextPainter(
      text: bName.toUpperCase(),
      fontSize: 39.0,
      bold: true,
      align: TextAlign.center,
      maxWidth: contentWidth,
    );
    if (canvas != null) {
      bNameTp.paint(
        canvas,
        Offset(padding + (contentWidth - bNameTp.width) / 2, y),
      );
    }
    y += bNameTp.height + 4;

    final testHeaderTp = _createTextPainter(
      text: '*** PRINTER TEST ***',
      fontSize: 26.0,
      bold: true,
      align: TextAlign.center,
      maxWidth: contentWidth,
    );
    if (canvas != null) {
      testHeaderTp.paint(
        canvas,
        Offset(padding + (contentWidth - testHeaderTp.width) / 2, y),
      );
    }
    y += testHeaderTp.height + 4;

    y += 3;
    y = _drawDivider(canvas, padding, y, contentWidth, isDouble: true);
    y += 4;

    final msgTp = _createTextPainter(
      text: 'Bluetooth Thermal Printer connected successfully!',
      fontSize: 22.5,
      align: TextAlign.center,
      maxWidth: contentWidth,
    );
    if (canvas != null) {
      msgTp.paint(
        canvas,
        Offset(padding + (contentWidth - msgTp.width) / 2, y),
      );
    }
    y += msgTp.height + 3;

    y = _drawRow(
      canvas: canvas,
      padding: padding,
      y: y,
      contentWidth: contentWidth,
      leftText: 'Paper Size:',
      rightText: is80mm ? '80mm (Wide)' : '58mm (Standard)',
      fontSize: 22.5,
      rightBold: true,
    );

    final testDateTp = _createTextPainter(
      text: 'Date: ${_dtFmt.format(DateTime.now())}',
      fontSize: 21.0,
      maxWidth: contentWidth,
    );
    if (canvas != null) {
      testDateTp.paint(canvas, Offset(padding, y));
    }
    y += testDateTp.height + 3;

    y += 3;
    y = _drawDivider(canvas, padding, y, contentWidth);
    y += 4;

    final double itemColWidth =
        is80mm ? contentWidth * 0.44 : contentWidth * 0.42;
    final double qtyColWidth =
        is80mm ? contentWidth * 0.14 : contentWidth * 0.13;
    final double priceColWidth =
        is80mm ? contentWidth * 0.21 : contentWidth * 0.225;
    final double totalColWidth =
        is80mm ? contentWidth * 0.21 : contentWidth * 0.225;
    const headerFontSize = 20.0;
    const itemFontSize = 20.0;

    final hItemTp = _createTextPainter(
      text: 'ITEM',
      fontSize: headerFontSize,
      bold: true,
      maxWidth: itemColWidth,
    );
    final hQtyTp = _createTextPainter(
      text: 'QTY',
      fontSize: headerFontSize,
      bold: true,
      align: TextAlign.center,
      maxWidth: qtyColWidth,
    );
    final hPriceTp = _createTextPainter(
      text: 'PRICE',
      fontSize: headerFontSize,
      bold: true,
      align: TextAlign.right,
      maxWidth: priceColWidth,
    );
    final hTotalTp = _createTextPainter(
      text: 'TOTAL',
      fontSize: headerFontSize,
      bold: true,
      align: TextAlign.right,
      maxWidth: totalColWidth,
    );

    if (canvas != null) {
      double curX = padding;
      hItemTp.paint(canvas, Offset(curX, y));
      curX += itemColWidth;
      hQtyTp.paint(canvas, Offset(curX + (qtyColWidth - hQtyTp.width) / 2, y));
      curX += qtyColWidth;
      hPriceTp.paint(
          canvas, Offset(curX + (priceColWidth - hPriceTp.width), y));
      curX += priceColWidth;
      hTotalTp.paint(
          canvas, Offset(curX + (totalColWidth - hTotalTp.width), y));
    }
    y += hItemTp.height + 3;
    y = _drawDivider(canvas, padding, y, contentWidth);
    y += 4;

    final testItems = [
      {
        'name': 'ટેસ્ટ આઇટમ ૧ (Test 1)',
        'qty': '1',
        'price': '₹25.00',
        'total': '₹25.00'
      },
      {
        'name': 'ટેસ્ટ આઇટમ ૨ (Test 2)',
        'qty': '2',
        'price': '₹25.00',
        'total': '₹50.00'
      },
    ];

    for (final tItem in testItems) {
      final itemTp = _createTextPainter(
        text: tItem['name']!,
        fontSize: itemFontSize,
        bold: true,
        maxWidth: itemColWidth - 4,
      );
      final qtyTp = _createTextPainter(
        text: tItem['qty']!,
        fontSize: itemFontSize,
        align: TextAlign.center,
        maxWidth: qtyColWidth,
      );
      final priceTp = _createTextPainter(
        text: tItem['price']!,
        fontSize: itemFontSize,
        align: TextAlign.right,
        maxWidth: priceColWidth,
      );
      final totalTp = _createTextPainter(
        text: tItem['total']!,
        fontSize: itemFontSize,
        bold: true,
        align: TextAlign.right,
        maxWidth: totalColWidth,
      );

      final double rowHeight = [
        itemTp.height,
        qtyTp.height,
        priceTp.height,
        totalTp.height,
      ].reduce((a, b) => a > b ? a : b);

      if (canvas != null) {
        double curX = padding;
        itemTp.paint(canvas, Offset(curX, y));
        curX += itemColWidth;
        qtyTp.paint(canvas, Offset(curX + (qtyColWidth - qtyTp.width) / 2, y));
        curX += qtyColWidth;
        priceTp.paint(
            canvas, Offset(curX + (priceColWidth - priceTp.width), y));
        curX += priceColWidth;
        totalTp.paint(
            canvas, Offset(curX + (totalColWidth - totalTp.width), y));
      }
      y += rowHeight + 3;
    }

    y += 2;
    y = _drawDivider(canvas, padding, y, contentWidth, isDouble: true);
    y += 4;

    y = _drawRow(
      canvas: canvas,
      padding: padding,
      y: y,
      contentWidth: contentWidth,
      leftText: 'TEST TOTAL:',
      rightText: '₹75.00',
      fontSize: 30.5,
      leftBold: true,
      rightBold: true,
    );

    y += 4;
    return y;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // DRAWING HELPERS
  // ═══════════════════════════════════════════════════════════════════════════

  static TextPainter _createTextPainter({
    required String text,
    required double fontSize,
    bool bold = false,
    bool italic = false,
    TextAlign align = TextAlign.left,
    double? maxWidth,
  }) {
    final span = TextSpan(
      text: text,
      style: TextStyle(
        color: const Color(0xFF000000),
        fontSize: fontSize,
        fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
        fontStyle: italic ? FontStyle.italic : FontStyle.normal,
        fontFamily: 'NotoSansGujarati',
        fontFamilyFallback: const [
          'NotoSansGujarati',
          'NotoSans',
          'Roboto',
          'sans-serif',
        ],
      ),
    );
    final tp = TextPainter(
      text: span,
      textAlign: align,
      textDirection: ui.TextDirection.ltr,
    );
    tp.layout(maxWidth: maxWidth ?? double.infinity);
    return tp;
  }

  static double _drawDivider(
    Canvas? canvas,
    double padding,
    double y,
    double contentWidth, {
    bool isDouble = false,
  }) {
    if (canvas != null) {
      final paint = Paint()
        ..color = const Color(0xFF000000)
        ..strokeWidth = isDouble ? 2.6 : 1.6;

      canvas.drawLine(
        Offset(padding, y),
        Offset(padding + contentWidth, y),
        paint,
      );

      if (isDouble) {
        canvas.drawLine(
          Offset(padding, y + 4),
          Offset(padding + contentWidth, y + 4),
          paint,
        );
      }
    }
    return y + (isDouble ? 5.0 : 2.0);
  }

  static double _drawRow({
    required Canvas? canvas,
    required double padding,
    required double y,
    required double contentWidth,
    required String leftText,
    required String rightText,
    required double fontSize,
    bool leftBold = false,
    bool rightBold = false,
  }) {
    final rightTp = _createTextPainter(
      text: rightText,
      fontSize: fontSize,
      bold: rightBold,
      align: TextAlign.right,
      maxWidth: contentWidth * 0.50,
    );

    final leftMaxWidth = contentWidth - rightTp.width - 6;
    final leftTp = _createTextPainter(
      text: leftText,
      fontSize: fontSize,
      bold: leftBold,
      maxWidth: leftMaxWidth,
    );

    final rowHeight =
        leftTp.height > rightTp.height ? leftTp.height : rightTp.height;

    if (canvas != null) {
      leftTp.paint(canvas, Offset(padding, y));
      rightTp.paint(
        canvas,
        Offset(padding + contentWidth - rightTp.width, y),
      );
    }

    return y + rowHeight + 4;
  }

  static String _sourceDisplay(Order order) {
    if (order.deliveryAppName != null && order.deliveryAppName!.isNotEmpty) {
      return '${order.orderSource} (${order.deliveryAppName})';
    }
    return order.orderSource;
  }

  /// Builds ESC/POS pulse kick command bytes for triggering an electronic cash drawer
  /// connected to the thermal printer DK (RJ11/RJ12) port.
  ///
  /// - [pin] == 2: Sends pulse to Pin 2 (Primary: `ESC p 0 25 250` -> `[27, 112, 0, 25, 250]`)
  /// - [pin] == 5: Sends pulse to Pin 5 (Alternative: `ESC p 1 25 250` -> `[27, 112, 1, 25, 250]`)
  /// - [pin] == null: Sends both Pin 2 and Pin 5 pulses in sequence for universal drawer compatibility.
  static List<int> buildCashDrawerKickBytes({int? pin}) {
    if (pin == 2) {
      return const [27, 112, 0, 25, 250];
    } else if (pin == 5) {
      return const [27, 112, 1, 25, 250];
    }
    // Universal sequence: Pin 2 kick followed immediately by Pin 5 kick
    return const [
      27, 112, 0, 25, 250, // Pin 2 kick pulse (t1=50ms, t2=500ms)
      27, 112, 1, 25, 250, // Pin 5 kick pulse (t1=50ms, t2=500ms)
    ];
  }
}

