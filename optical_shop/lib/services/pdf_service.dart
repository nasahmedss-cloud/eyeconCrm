import 'dart:convert';
import 'dart:io' as io;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import '../core/utils/kolkata_time.dart';
import '../data/models/shop_profile_model.dart';
import '../data/models/order_model.dart';
import '../data/models/customer_model.dart';

/// Supported invoice PDF templates.
enum InvoiceTemplate {
  detailed,
  customerWithoutPower;

  String get label {
    switch (this) {
      case InvoiceTemplate.detailed:
        return 'Detailed Invoice – With Lens Power';
      case InvoiceTemplate.customerWithoutPower:
        return 'Customer Invoice – Without Lens Power';
    }
  }

  bool get includePrescription => this == InvoiceTemplate.detailed;
}

/// In-memory cached record for an invoice PDF.
class CachedPdfRecord {
  final String shopId;
  final String orderId;
  final String invoiceNumber;
  final InvoiceTemplate template;
  final String fingerprint;
  final Uint8List bytes;
  final String? filePath;
  final DateTime cachedAt;

  const CachedPdfRecord({
    required this.shopId,
    required this.orderId,
    required this.invoiceNumber,
    this.template = InvoiceTemplate.detailed,
    required this.fingerprint,
    required this.bytes,
    this.filePath,
    required this.cachedAt,
  });
}

class PdfService {
  // In-memory cache for generated PDF bytes (fastest retrieval, 0-1ms)
  static final Map<String, CachedPdfRecord> _pdfCache = {};

  // In-memory cache for decoded/fetched shop logo bytes
  static final Map<String, Uint8List> _logoBytesCache = {};
  // Short-circuit broken/unreachable remote logo URLs so they never stall PDF rendering
  static final Map<String, DateTime> _failedLogoUrls = {};

  static String _buildCacheKey(
    String shopId,
    String orderId, [
    InvoiceTemplate template = InvoiceTemplate.detailed,
  ]) {
    return '${shopId.trim()}_${orderId.trim()}_${template.name}';
  }

  /// Computes a content-sensitive fingerprint of shop & order data.
  /// Any change in financial numbers, status, template, or shop branding alters this fingerprint.
  static String computeFingerprint({
    required ShopProfileModel shop,
    required OrderModel order,
    CustomerModel? customer,
    InvoiceTemplate template = InvoiceTemplate.detailed,
  }) {
    final itemsSig = order.items
        .map((i) =>
            '${i.title}:${i.category}:${i.quantity}:${i.price}:${i.discountType}:${i.discountValue}:${i.effectiveDiscountAmount}:${i.effectiveFinalPrice}')
        .join(';');
    return [
      'v4_premium_navy_logo',
      template.name,
      shop.shopId,
      shop.shopName,
      shop.address,
      shop.phone,
      shop.email,
      shop.gstNumber,
      shop.defaultGstRate,
      shop.resolvedLogoUrl,
      shop.invoiceTerms,
      shop.invoiceFooter,
      order.id,
      order.invoiceNumber,
      order.customerName,
      order.customerPhone,
      order.customerAddress,
      order.grossSubtotal,
      order.discount,
      order.taxAmount,
      order.netTotal,
      order.paidAmount,
      order.remainingAmount,
      order.paymentStatus.name,
      order.paymentMethod.name,
      order.payments.length,
      itemsSig,
      order.orderDate.millisecondsSinceEpoch,
      customer?.address ?? '',
    ].join('|');
  }

  /// High-performance invoice PDF retrieval.
  /// Reuses verified cached PDF bytes if still valid and unchanged,
  /// avoiding redundant generation on modal openings, preview rebuilds, and sharing.
  static Future<Uint8List> getOrGenerateInvoicePdf({
    required ShopProfileModel shop,
    required OrderModel order,
    CustomerModel? customer,
    InvoiceTemplate template = InvoiceTemplate.detailed,
    bool forceRegenerate = false,
  }) async {
    // Multi-shop security validation: invoice must match active shop
    if (order.shopId.isNotEmpty &&
        shop.shopId.isNotEmpty &&
        order.shopId != shop.shopId) {
      throw Exception('Security violation: Cannot access invoice from another shop.');
    }

    final key = _buildCacheKey(shop.shopId, order.id, template);
    final currentFingerprint = computeFingerprint(
      shop: shop,
      order: order,
      customer: customer,
      template: template,
    );

    if (!forceRegenerate && _pdfCache.containsKey(key)) {
      final cached = _pdfCache[key]!;
      // Multi-shop isolation & data freshness verification
      if (cached.shopId == shop.shopId &&
          cached.orderId == order.id &&
          cached.template == template &&
          cached.fingerprint == currentFingerprint &&
          cached.bytes.isNotEmpty) {
        return cached.bytes;
      }
    }

    // Generate fresh PDF
    return generateInvoicePdf(
      shop: shop,
      order: order,
      customer: customer,
      template: template,
    );
  }

  /// Invalidate cached PDF for an order (e.g. after payment, cancellation, or edit).
  static void invalidateCache({String? shopId, String? orderId}) {
    if (orderId != null && shopId != null) {
      _pdfCache.removeWhere((k, v) => v.shopId == shopId && v.orderId == orderId);
    } else if (orderId != null) {
      _pdfCache.removeWhere((k, v) => v.orderId == orderId);
    } else if (shopId != null) {
      _pdfCache.removeWhere((k, v) => v.shopId == shopId);
    } else {
      _pdfCache.clear();
    }
  }

  /// Clear all cached PDFs and logos across all shops.
  static void clearAllCache() {
    _pdfCache.clear();
    _logoBytesCache.clear();
    _failedLogoUrls.clear();
  }

  /// Clear cached logo bytes.
  static void clearLogoCache([String? url]) {
    if (url != null) {
      _logoBytesCache.remove(url);
      _failedLogoUrls.remove(url);
    } else {
      _logoBytesCache.clear();
      _failedLogoUrls.clear();
    }
  }

  /// Checks if a valid cached PDF exists for the given order, shop, and template.
  static bool isPdfCached({
    required ShopProfileModel shop,
    required OrderModel order,
    CustomerModel? customer,
    InvoiceTemplate template = InvoiceTemplate.detailed,
  }) {
    final key = _buildCacheKey(shop.shopId, order.id, template);
    if (!_pdfCache.containsKey(key)) return false;
    final cached = _pdfCache[key]!;
    final currentFingerprint = computeFingerprint(
      shop: shop,
      order: order,
      customer: customer,
      template: template,
    );
    return cached.shopId == shop.shopId &&
        cached.orderId == order.id &&
        cached.template == template &&
        cached.fingerprint == currentFingerprint &&
        cached.bytes.isNotEmpty;
  }

  /// Returns the cached file path if available on disk.
  static String? getCachedFilePath({
    required ShopProfileModel shop,
    required OrderModel order,
    InvoiceTemplate template = InvoiceTemplate.detailed,
  }) {
    final key = _buildCacheKey(shop.shopId, order.id, template);
    return _pdfCache[key]?.filePath;
  }

  // Premium Blue & White Palette Constants
  static final PdfColor _navyPrimary = PdfColor.fromHex('#082B68');
  static final PdfColor _royalBlue = PdfColor.fromHex('#1765D1');
  static final PdfColor _lightBlueSurface = PdfColor.fromHex('#EEF4FF');
  static final PdfColor _rowAltBg = PdfColor.fromHex('#F8FAFF');
  static final PdfColor _totalsRowBg = PdfColor.fromHex('#E4EEFF');
  static final PdfColor _successGreen = PdfColor.fromHex('#22C55E');

  // Shared / Report Palette Aliases
  static final PdfColor _darkBlue = PdfColor.fromHex('#082B68');
  static final PdfColor _navyAccent = PdfColor.fromHex('#1765D1');
  static final PdfColor _lightBlueBg = PdfColor.fromHex('#EEF4FF');
  static final PdfColor _lightBlueBorder = PdfColor.fromHex('#C7DAFA');
  static final PdfColor _grayBorder = PdfColor.fromHex('#DCE5F2');
  static final PdfColor _textPrimary = PdfColor.fromHex('#0F172A');
  static final PdfColor _textSecondary = PdfColor.fromHex('#475569');
  static final PdfColor _textMuted = PdfColor.fromHex('#64748B');

  // Status Badge Colors
  static final PdfColor _badgePaidBg = PdfColor.fromHex('#DCFCE7');
  static final PdfColor _badgePaidBorder = PdfColor.fromHex('#22C55E');
  static final PdfColor _badgePaidText = PdfColor.fromHex('#15803D');

  static final PdfColor _statusPaidBg = PdfColor.fromHex('#DCFCE7');
  static final PdfColor _statusPaidText = PdfColor.fromHex('#15803D');

  static final PdfColor _statusPartialBg = PdfColor.fromHex('#FEF3C7');
  static final PdfColor _statusPartialBorder = PdfColor.fromHex('#F59E0B');
  static final PdfColor _statusPartialText = PdfColor.fromHex('#B45309');

  static final PdfColor _statusUnpaidBg = PdfColor.fromHex('#FEE2E2');
  static final PdfColor _statusUnpaidBorder = PdfColor.fromHex('#EF4444');
  static final PdfColor _statusUnpaidText = PdfColor.fromHex('#B91C1C');

  // Vector SVG Path for Indian Rupee Symbol (₹)
  static const String _rupeePath =
      'M18 6H6V4h12v2zm0 3H6V7h12v2zm-6 2c2.2 0 4-1.8 4-4H6v2h6c1.1 0 2 .9 2 2s-.9 2-2 2H6v2h4.5l5.5 7h2.5l-6-7.6c2.1-.4 3.5-2.2 3.5-4.4z';

  static pw.Widget _rupeeIcon({double size = 8.5, PdfColor? color}) {
    final effectiveColor = color ?? _textPrimary;
    final hex = effectiveColor.toHex().replaceFirst('#', '');
    return pw.Container(
      width: size,
      height: size,
      margin: const pw.EdgeInsets.only(right: 2),
      child: pw.SvgImage(
        svg: '<svg viewBox="0 0 24 24"><path fill="#$hex" d="$_rupeePath"/></svg>',
      ),
    );
  }

  static String _formatIndianCurrency(double value) {
    final parts = value.toStringAsFixed(2).split('.');
    final whole = parts[0];
    final dec = parts[1];

    if (whole.length <= 3) {
      return '$whole.$dec';
    }
    final last3 = whole.substring(whole.length - 3);
    var remaining = whole.substring(0, whole.length - 3);
    final chunks = <String>[];
    while (remaining.length > 2) {
      chunks.insert(0, remaining.substring(remaining.length - 2));
      remaining = remaining.substring(0, remaining.length - 2);
    }
    if (remaining.isNotEmpty) {
      chunks.insert(0, remaining);
    }
    return '${chunks.join(',')},$last3.$dec';
  }

  static pw.Widget _formatPrice(
    double amount, {
    double fontSize = 8.5,
    pw.FontWeight fontWeight = pw.FontWeight.normal,
    PdfColor? color,
    bool isNegative = false,
  }) {
    final effectiveColor = color ?? _textPrimary;
    return pw.Row(
      mainAxisSize: pw.MainAxisSize.min,
      crossAxisAlignment: pw.CrossAxisAlignment.center,
      children: [
        if (isNegative)
          pw.Text(
            '- ',
            style: pw.TextStyle(fontSize: fontSize, fontWeight: fontWeight, color: effectiveColor),
          ),
        _rupeeIcon(size: fontSize * 0.88, color: effectiveColor),
        pw.Text(
          _formatIndianCurrency(amount.abs()),
          style: pw.TextStyle(fontSize: fontSize, fontWeight: fontWeight, color: effectiveColor),
        ),
      ],
    );
  }

  static pw.Widget _buildStatusBadge(PaymentStatus status) {
    PdfColor bg;
    PdfColor border;
    PdfColor text;
    String label;

    switch (status) {
      case PaymentStatus.paid:
        bg = _badgePaidBg;
        border = _badgePaidBorder;
        text = _badgePaidText;
        label = 'PAID';
        break;
      case PaymentStatus.partiallyPaid:
        bg = _statusPartialBg;
        border = _statusPartialBorder;
        text = _statusPartialText;
        label = 'PARTIALLY PAID';
        break;
      case PaymentStatus.pending:
        bg = _statusUnpaidBg;
        border = _statusUnpaidBorder;
        text = _statusUnpaidText;
        label = 'UNPAID';
        break;
      case PaymentStatus.refundPending:
        bg = _statusPartialBg;
        border = _statusPartialBorder;
        text = _statusPartialText;
        label = 'REFUND PENDING';
        break;
      case PaymentStatus.partiallyRefunded:
        bg = _statusPartialBg;
        border = _statusPartialBorder;
        text = _statusPartialText;
        label = 'PARTIALLY REFUNDED';
        break;
      case PaymentStatus.refunded:
        bg = PdfColor.fromHex('#FEE2E2');
        border = PdfColor.fromHex('#FCA5A5');
        text = PdfColor.fromHex('#991B1B');
        label = 'REFUNDED';
        break;
    }

    return pw.Container(
      padding: const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      decoration: pw.BoxDecoration(
        color: bg,
        borderRadius: const pw.BorderRadius.all(pw.Radius.circular(4)),
        border: pw.Border.all(color: border, width: 0.5),
      ),
      child: pw.Text(
        label,
        style: pw.TextStyle(
          fontSize: 8,
          fontWeight: pw.FontWeight.bold,
          color: text,
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  static String _formatInvoiceDate(DateTime dt) {
    final kolkataDt = KolkataTime.toKolkata(dt);
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    return '${kolkataDt.day} ${months[kolkataDt.month - 1]} ${kolkataDt.year}';
  }

  static String _formatCategory(String cat) {
    final trimmed = cat.trim();
    if (trimmed.isEmpty) return 'General';
    final lower = trimmed.toLowerCase();
    if (lower == 'frames' || lower == 'frame') return 'Frame';
    if (lower == 'lenses' || lower == 'lens') return 'Lens';
    if (lower == 'contact lens' || lower == 'contact lenses' || lower == 'contacts') return 'Contact Lens';
    if (lower == 'sunglass' || lower == 'sunglasses') return 'Sunglasses';
    if (lower == 'accessories' || lower == 'accessory') return 'Accessory';
    return trimmed[0].toUpperCase() + trimmed.substring(1);
  }

  static String _formatOpticalPower(String? raw) {
    if (raw == null || raw.trim().isEmpty || raw.trim() == '-') return '-';
    final trimmed = raw.trim();
    final normalized = trimmed.replaceAll('−', '-');
    final numVal = double.tryParse(normalized);
    if (numVal != null) {
      if (numVal == 0) return '0.00';
      final sign = numVal > 0 ? '+' : '';
      return '$sign${numVal.toStringAsFixed(2)}';
    }
    return trimmed;
  }

  static String _formatAxis(String? raw) {
    if (raw == null || raw.trim().isEmpty || raw.trim() == '-') return '-';
    final trimmed = raw.trim();
    if (trimmed.endsWith('°') || trimmed.toLowerCase().endsWith('deg')) {
      return trimmed;
    }
    final numVal = int.tryParse(trimmed);
    if (numVal != null) {
      return '$numVal';
    }
    return trimmed;
  }

  static String _formatOptionalValue(String? raw) {
    if (raw == null || raw.trim().isEmpty || raw.trim() == '-') return '-';
    return raw.trim();
  }

  static String _sanitizePdfText(String text) {
    return text.replaceAll('—', '-').replaceAll('–', '-');
  }

  static pw.Widget _buildSectionHeaderBanner(String title, {bool royalAccent = false}) {
    return pw.Container(
      width: double.infinity,
      padding: const pw.EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      decoration: pw.BoxDecoration(
        color: royalAccent ? _royalBlue : _navyPrimary,
        borderRadius: const pw.BorderRadius.only(
          topLeft: pw.Radius.circular(5),
          topRight: pw.Radius.circular(5),
        ),
      ),
      child: pw.Text(
        title,
        style: pw.TextStyle(
          fontSize: 8,
          fontWeight: pw.FontWeight.bold,
          color: PdfColors.white,
          letterSpacing: 0.7,
        ),
      ),
    );
  }

  static pw.Widget _buildDetailRow({
    required String label,
    required String value,
    pw.Widget? customValueWidget,
    double labelWidth = 54,
  }) {
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(vertical: 2.5),
      child: pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.SizedBox(
            width: labelWidth,
            child: pw.Text(
              label,
              style: pw.TextStyle(
                fontSize: 8,
                fontWeight: pw.FontWeight.bold,
                color: _textMuted,
              ),
            ),
          ),
          pw.Text(
            ':  ',
            style: pw.TextStyle(
              fontSize: 8,
              color: _textMuted,
            ),
          ),
          if (customValueWidget != null)
            customValueWidget
          else
            pw.Expanded(
              child: pw.Text(
                value.trim().isNotEmpty ? value.trim() : '-',
                style: pw.TextStyle(
                  fontSize: 8.5,
                  fontWeight: pw.FontWeight.bold,
                  color: _textPrimary,
                ),
                maxLines: 2,
              ),
            ),
        ],
      ),
    );
  }

  static pw.Widget _buildTableCell(
    String text, {
    bool isHeader = false,
    bool isBold = false,
    pw.TextAlign align = pw.TextAlign.left,
    double fontSize = 8.0,
    PdfColor? textColor,
  }) {
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      child: pw.Text(
        text,
        style: pw.TextStyle(
          fontSize: fontSize,
          fontWeight: (isHeader || isBold) ? pw.FontWeight.bold : pw.FontWeight.normal,
          color: textColor ?? (isHeader ? _navyPrimary : _textPrimary),
        ),
        textAlign: align,
      ),
    );
  }

  static pw.Widget _buildPriceCell(
    double amount, {
    pw.Alignment alignment = pw.Alignment.centerRight,
    double fontSize = 7.8,
    pw.FontWeight fontWeight = pw.FontWeight.normal,
    PdfColor? color,
    bool isNegative = false,
    String? subLabel,
  }) {
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 5.5),
      child: pw.Align(
        alignment: alignment,
        child: pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.end,
          mainAxisSize: pw.MainAxisSize.min,
          children: [
            _formatPrice(
              amount,
              fontSize: fontSize,
              fontWeight: fontWeight,
              color: color ?? _textPrimary,
              isNegative: isNegative,
            ),
            if (subLabel != null && subLabel.isNotEmpty) ...[
              pw.SizedBox(height: 1),
              pw.Text(
                subLabel,
                style: pw.TextStyle(
                  fontSize: 6.3,
                  color: _badgePaidText,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  static pw.Widget _buildTotalLine({
    required String label,
    required double amount,
    bool isNegative = false,
    bool isBold = false,
    PdfColor? labelColor,
    PdfColor? amountColor,
    double fontSize = 8.5,
  }) {
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(vertical: 2.2),
      child: pw.Row(
        mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
        crossAxisAlignment: pw.CrossAxisAlignment.center,
        children: [
          pw.Text(
            label,
            style: pw.TextStyle(
              fontSize: fontSize,
              fontWeight: isBold ? pw.FontWeight.bold : pw.FontWeight.normal,
              color: labelColor ?? _textSecondary,
            ),
          ),
          _formatPrice(
            amount,
            fontSize: fontSize,
            fontWeight: isBold ? pw.FontWeight.bold : pw.FontWeight.normal,
            color: amountColor ?? _textPrimary,
            isNegative: isNegative,
          ),
        ],
      ),
    );
  }

  static String _getShopInitials(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return 'OC';
    final parts = trimmed.split(RegExp(r'\s+'));
    if (parts.length >= 2 && parts[0].isNotEmpty && parts[1].isNotEmpty) {
      return '${parts[0][0]}${parts[1][0]}'.toUpperCase();
    }
    return trimmed.substring(0, trimmed.length.clamp(1, 2)).toUpperCase();
  }

  static bool _isSupportedPdfImageBytes(Uint8List bytes) {
    if (bytes.length < 4) return false;
    // PNG magic bytes: 89 50 4E 47
    final isPng = bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47;
    // JPEG magic bytes: FF D8 FF
    final isJpeg = bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF;
    return isPng || isJpeg;
  }

  static Future<pw.MemoryImage?> _loadLogoImage(ShopProfileModel shop) async {
    Future<pw.MemoryImage?> tryLoadAsset(String assetPath) async {
      try {
        Uint8List? bytes = _logoBytesCache[assetPath];
        if (bytes == null || bytes.isEmpty) {
          final data = await rootBundle.load(assetPath);
          bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
          if (bytes.isNotEmpty && _isSupportedPdfImageBytes(bytes)) {
            _logoBytesCache[assetPath] = bytes;
          }
        }
        if (bytes.isNotEmpty && _isSupportedPdfImageBytes(bytes)) {
          return pw.MemoryImage(bytes);
        }
      } catch (_) {}
      return null;
    }

    // 1. Try custom uploaded shop logo (data URI, asset path, or remote URL)
    if (shop.hasCustomLogo) {
      final url = shop.resolvedLogoUrl;
      final failedAt = _failedLogoUrls[url];
      final skipFetch = failedAt != null &&
          DateTime.now().difference(failedAt).inMinutes < 5;
      if (!skipFetch) {
        try {
          if (url.startsWith('assets/')) {
            final assetImg = await tryLoadAsset(url);
            if (assetImg != null) return assetImg;
          } else {
            Uint8List? cachedLogoBytes = _logoBytesCache[url];
            if (cachedLogoBytes == null || cachedLogoBytes.isEmpty) {
              if (url.startsWith('data:image/')) {
                final commaIdx = url.indexOf(',');
                final base64Str = (commaIdx != -1 ? url.substring(commaIdx + 1) : url)
                    .replaceAll(RegExp(r'\s+'), '');
                cachedLogoBytes = base64Decode(base64Str);
              } else if (url.startsWith('http://') || url.startsWith('https://')) {
                final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 2));
                if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
                  cachedLogoBytes = res.bodyBytes;
                } else {
                  _failedLogoUrls[url] = DateTime.now();
                }
              }
              if (cachedLogoBytes != null &&
                  cachedLogoBytes.isNotEmpty &&
                  _isSupportedPdfImageBytes(cachedLogoBytes)) {
                _logoBytesCache[url] = cachedLogoBytes;
              }
            }
            if (cachedLogoBytes != null &&
                cachedLogoBytes.isNotEmpty &&
                _isSupportedPdfImageBytes(cachedLogoBytes)) {
              return pw.MemoryImage(cachedLogoBytes);
            }
          }
        } catch (_) {
          // Remember failure briefly so subsequent PDF previews render immediately
          _failedLogoUrls[url] = DateTime.now();
        }
      }
    }

    // 2. Fallback to bundled Opti CRM logo asset so invoice always shows a crisp logo
    return tryLoadAsset('assets/images/opti_crm_logo.png');
  }

  static Future<Uint8List> generateInvoicePdf({
    required ShopProfileModel shop,
    required OrderModel order,
    CustomerModel? customer,
    InvoiceTemplate template = InvoiceTemplate.detailed,
    bool compress = true,
  }) async {
    final pdf = pw.Document(compress: compress);

    // Load custom shop logo, or fall back to default bundled logo asset
    final pw.MemoryImage? logoImage = await _loadLogoImage(shop);

    // Resolve address
    final resolvedAddress = order.customerAddress.trim().isNotEmpty
        ? order.customerAddress.trim()
        : (customer?.address.trim().isNotEmpty == true ? customer!.address.trim() : '');

    // Check if prescription has actual values (never show empty prescription section!)
    final includePrescription =
        template.includePrescription && order.hasPrescriptionValues;
    final hasPd = includePrescription &&
        (order.prescription!.rightEye.pd.trim().isNotEmpty ||
            order.prescription!.leftEye.pd.trim().isNotEmpty);

    // Prepare purchased items list with per-item original price, discount & final price
    final displayItems = <({
      String title,
      String category,
      int quantity,
      double originalPrice,
      double discountAmount,
      String discountLabel,
      double finalPrice,
    })>[];

    if (order.items.isNotEmpty) {
      for (final item in order.items) {
        final lineGross = item.totalPrice;
        final discAmt = item.effectiveDiscountAmount;
        final discLabel = (discAmt > 0 && item.isPercentDiscount && item.discountValue > 0)
            ? '${item.discountValue == item.discountValue.roundToDouble() ? item.discountValue.toStringAsFixed(0) : item.discountValue.toStringAsFixed(1)}% off'
            : '';
        displayItems.add((
          title: item.title,
          category: _formatCategory(item.category),
          quantity: item.quantity,
          originalPrice: lineGross,
          discountAmount: discAmt,
          discountLabel: discLabel,
          finalPrice: item.effectiveFinalPrice,
        ));
      }
    } else {
      final hasFrame = order.frameName.trim().isNotEmpty;
      final hasLens = order.lensName.trim().isNotEmpty;
      final fallbackTotal = order.grossSubtotal > 0 ? order.grossSubtotal : order.netTotal;
      final fallbackDisc = order.discount;
      if (hasFrame && hasLens) {
        final halfGross = double.parse((fallbackTotal / 2).toStringAsFixed(2));
        final otherGross = double.parse((fallbackTotal - halfGross).toStringAsFixed(2));
        final halfDisc = double.parse((fallbackDisc / 2).toStringAsFixed(2));
        final otherDisc = double.parse((fallbackDisc - halfDisc).toStringAsFixed(2));
        displayItems.add((
          title: order.frameName.trim(),
          category: 'Frame',
          quantity: 1,
          originalPrice: halfGross,
          discountAmount: halfDisc,
          discountLabel: '',
          finalPrice: (halfGross - halfDisc).clamp(0.0, double.infinity),
        ));
        displayItems.add((
          title: order.lensName.trim(),
          category: 'Lens',
          quantity: 1,
          originalPrice: otherGross,
          discountAmount: otherDisc,
          discountLabel: '',
          finalPrice: (otherGross - otherDisc).clamp(0.0, double.infinity),
        ));
      } else if (hasFrame) {
        displayItems.add((
          title: order.frameName.trim(),
          category: 'Frame',
          quantity: 1,
          originalPrice: fallbackTotal,
          discountAmount: fallbackDisc,
          discountLabel: '',
          finalPrice: (fallbackTotal - fallbackDisc).clamp(0.0, double.infinity),
        ));
      } else if (hasLens) {
        displayItems.add((
          title: order.lensName.trim(),
          category: 'Lens',
          quantity: 1,
          originalPrice: fallbackTotal,
          discountAmount: fallbackDisc,
          discountLabel: '',
          finalPrice: (fallbackTotal - fallbackDisc).clamp(0.0, double.infinity),
        ));
      } else {
        displayItems.add((
          title: 'General Optical Sale',
          category: 'General',
          quantity: 1,
          originalPrice: fallbackTotal,
          discountAmount: fallbackDisc,
          discountLabel: '',
          finalPrice: (fallbackTotal - fallbackDisc).clamp(0.0, double.infinity),
        ));
      }
    }

    // Aggregate totals from items (consistent with summary card)
    final tableTotalOriginal = displayItems.fold<double>(0.0, (s, i) => s + i.originalPrice);
    final tableTotalDiscount = displayItems.fold<double>(0.0, (s, i) => s + i.discountAmount);
    final tableTotalFinal = displayItems.fold<double>(0.0, (s, i) => s + i.finalPrice);
    final summarySubtotal = order.grossSubtotal > 0 ? order.grossSubtotal : tableTotalOriginal;
    final summaryDiscount = order.discount > 0 ? order.discount : tableTotalDiscount;
    final taxableBase = (summarySubtotal - summaryDiscount).clamp(0.0, double.infinity);
    final effectiveGstRate = (order.taxAmount > 0 && taxableBase > 0)
        ? ((order.taxAmount / taxableBase) * 100).roundToDouble()
        : shop.defaultGstRate;

    final resolvedShopName =
        _sanitizePdfText(shop.shopName.trim().isNotEmpty ? shop.shopName.trim() : 'Optical Shop');

    // Shop address formatted
    final shopAddressParts = [
      if (shop.address.trim().isNotEmpty) shop.address.trim(),
      if (shop.city.trim().isNotEmpty) shop.city.trim(),
      if (shop.state.trim().isNotEmpty) shop.state.trim(),
      if (shop.pincode.trim().isNotEmpty) shop.pincode.trim(),
    ];
    final formattedShopAddress = shopAddressParts.join(', ');

    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.fromLTRB(28, 22, 28, 24),
        footer: (pw.Context ctx) {
          return pw.Container(
            margin: const pw.EdgeInsets.only(top: 10),
            padding: const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: pw.BoxDecoration(
              color: _lightBlueSurface,
              borderRadius: const pw.BorderRadius.all(pw.Radius.circular(4)),
            ),
            child: pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text(
                  shop.invoiceFooter.trim().isNotEmpty
                      ? _sanitizePdfText(shop.invoiceFooter.trim())
                      : 'Thank you for choosing $resolvedShopName for your vision care!',
                  style: pw.TextStyle(
                    fontSize: 7.2,
                    fontWeight: pw.FontWeight.bold,
                    color: _navyPrimary,
                  ),
                ),
                pw.Text(
                  'Page ${ctx.pageNumber} of ${ctx.pagesCount}',
                  style: pw.TextStyle(fontSize: 7, color: _textMuted),
                ),
              ],
            ),
          );
        },
        build: (pw.Context context) {
          return [
            // Premium Top Navy & Royal Blue Accent Strip
            pw.Container(
              height: 5,
              width: double.infinity,
              decoration: pw.BoxDecoration(
                color: _navyPrimary,
                borderRadius: const pw.BorderRadius.all(pw.Radius.circular(2.5)),
              ),
              child: pw.Align(
                alignment: pw.Alignment.centerRight,
                child: pw.Container(
                  width: 140,
                  height: 5,
                  decoration: pw.BoxDecoration(
                    color: _royalBlue,
                    borderRadius: const pw.BorderRadius.only(
                      topRight: pw.Radius.circular(2.5),
                      bottomRight: pw.Radius.circular(2.5),
                    ),
                  ),
                ),
              ),
            ),
            pw.SizedBox(height: 14),

            // 1. Header Section: Shop Logo & Info | Invoice Metadata Box
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                // Left: Shop Branding
                pw.Expanded(
                  flex: 6,
                  child: pw.Row(
                    crossAxisAlignment: pw.CrossAxisAlignment.start,
                    children: [
                      if (logoImage != null)
                        pw.Container(
                          width: 62,
                          height: 62,
                          margin: const pw.EdgeInsets.only(right: 12),
                          padding: const pw.EdgeInsets.all(4),
                          decoration: pw.BoxDecoration(
                            color: PdfColors.white,
                            borderRadius: const pw.BorderRadius.all(pw.Radius.circular(8)),
                            border: pw.Border.all(color: _lightBlueBorder, width: 0.8),
                          ),
                          child: pw.Image(logoImage, fit: pw.BoxFit.contain),
                        )
                      else
                        pw.Container(
                          width: 56,
                          height: 56,
                          margin: const pw.EdgeInsets.only(right: 12),
                          decoration: pw.BoxDecoration(
                            color: _navyPrimary,
                            borderRadius: const pw.BorderRadius.all(pw.Radius.circular(8)),
                          ),
                          alignment: pw.Alignment.center,
                          child: pw.Text(
                            _getShopInitials(resolvedShopName),
                            style: pw.TextStyle(
                              fontSize: 18,
                              fontWeight: pw.FontWeight.bold,
                              color: PdfColors.white,
                              letterSpacing: 0.8,
                            ),
                          ),
                        ),
                      pw.Expanded(
                        child: pw.Column(
                          crossAxisAlignment: pw.CrossAxisAlignment.start,
                          children: [
                            pw.Text(
                              resolvedShopName,
                              style: pw.TextStyle(
                                fontSize: 18,
                                fontWeight: pw.FontWeight.bold,
                                color: _navyPrimary,
                                letterSpacing: 0.2,
                              ),
                            ),
                            if (formattedShopAddress.isNotEmpty) ...[
                              pw.SizedBox(height: 3),
                              pw.Text(
                                _sanitizePdfText(formattedShopAddress),
                                style: pw.TextStyle(fontSize: 8, color: _textSecondary),
                              ),
                            ],
                            if (shop.phone.trim().isNotEmpty) ...[
                              pw.SizedBox(height: 2),
                              pw.Text(
                                'Phone: ${shop.phone.trim()}',
                                style: pw.TextStyle(fontSize: 8, color: _textSecondary),
                              ),
                            ],
                            if (shop.email.trim().isNotEmpty) ...[
                              pw.SizedBox(height: 2),
                              pw.Text(
                                'Email: ${shop.email.trim()}',
                                style: pw.TextStyle(fontSize: 8, color: _textSecondary),
                              ),
                            ],
                            if (shop.gstNumber.trim().isNotEmpty) ...[
                              pw.SizedBox(height: 2),
                              pw.Text(
                                'GSTIN: ${shop.gstNumber.trim()}',
                                style: pw.TextStyle(
                                  fontSize: 8,
                                  fontWeight: pw.FontWeight.bold,
                                  color: _royalBlue,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                pw.SizedBox(width: 14),
                // Right: Premium Invoice Card
                pw.Container(
                  width: 185,
                  padding: const pw.EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                  decoration: pw.BoxDecoration(
                    color: _lightBlueSurface,
                    borderRadius: const pw.BorderRadius.all(pw.Radius.circular(8)),
                    border: pw.Border.all(color: _lightBlueBorder, width: 0.8),
                  ),
                  child: pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.end,
                    children: [
                      pw.Text(
                        'INVOICE',
                        style: pw.TextStyle(
                          fontSize: 17,
                          fontWeight: pw.FontWeight.bold,
                          color: _navyPrimary,
                          letterSpacing: 1.2,
                        ),
                      ),
                      pw.SizedBox(height: 4),
                      pw.Text(
                        order.invoiceNumber,
                        style: pw.TextStyle(
                          fontSize: 9.5,
                          fontWeight: pw.FontWeight.bold,
                          color: _royalBlue,
                        ),
                      ),
                      pw.SizedBox(height: 3),
                      pw.Text(
                        'Date: ${_formatInvoiceDate(order.orderDate)}',
                        style: pw.TextStyle(fontSize: 8.2, color: _textSecondary),
                      ),
                      pw.SizedBox(height: 7),
                      _buildStatusBadge(order.paymentStatus),
                    ],
                  ),
                ),
              ],
            ),
            pw.SizedBox(height: 14),

            // 2. Customer Details & Payment Details (Two Separate Rounded Cards)
            pw.Row(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                // Customer Details Card
                pw.Expanded(
                  child: pw.Container(
                    decoration: pw.BoxDecoration(
                      color: PdfColors.white,
                      borderRadius: const pw.BorderRadius.all(pw.Radius.circular(6)),
                      border: pw.Border.all(color: _lightBlueBorder, width: 0.7),
                    ),
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        pw.Container(
                          width: double.infinity,
                          padding: const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
                          decoration: pw.BoxDecoration(
                            color: _lightBlueSurface,
                            borderRadius: const pw.BorderRadius.only(
                              topLeft: pw.Radius.circular(5.5),
                              topRight: pw.Radius.circular(5.5),
                            ),
                          ),
                          child: pw.Text(
                            'CUSTOMER DETAILS',
                            style: pw.TextStyle(
                              fontSize: 7.8,
                              fontWeight: pw.FontWeight.bold,
                              color: _navyPrimary,
                              letterSpacing: 0.6,
                            ),
                          ),
                        ),
                        pw.Container(height: 0.6, color: _lightBlueBorder),
                        pw.Padding(
                          padding: const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          child: pw.Column(
                            crossAxisAlignment: pw.CrossAxisAlignment.start,
                            children: [
                              _buildDetailRow(label: 'Name', value: order.customerName),
                              _buildDetailRow(label: 'Mobile', value: order.customerPhone),
                              _buildDetailRow(label: 'Address', value: resolvedAddress),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                pw.SizedBox(width: 12),
                // Payment Details Card
                pw.Expanded(
                  child: pw.Container(
                    decoration: pw.BoxDecoration(
                      color: PdfColors.white,
                      borderRadius: const pw.BorderRadius.all(pw.Radius.circular(6)),
                      border: pw.Border.all(color: _lightBlueBorder, width: 0.7),
                    ),
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        pw.Container(
                          width: double.infinity,
                          padding: const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
                          decoration: pw.BoxDecoration(
                            color: _lightBlueSurface,
                            borderRadius: const pw.BorderRadius.only(
                              topLeft: pw.Radius.circular(5.5),
                              topRight: pw.Radius.circular(5.5),
                            ),
                          ),
                          child: pw.Text(
                            'PAYMENT DETAILS',
                            style: pw.TextStyle(
                              fontSize: 7.8,
                              fontWeight: pw.FontWeight.bold,
                              color: _navyPrimary,
                              letterSpacing: 0.6,
                            ),
                          ),
                        ),
                        pw.Container(height: 0.6, color: _lightBlueBorder),
                        pw.Padding(
                          padding: const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          child: pw.Column(
                            crossAxisAlignment: pw.CrossAxisAlignment.start,
                            children: [
                              _buildDetailRow(label: 'Method', value: order.paymentMethodText),
                              _buildDetailRow(
                                label: 'Status',
                                value: '',
                                customValueWidget: _buildStatusBadge(order.paymentStatus),
                              ),
                              _buildDetailRow(
                                label: 'Inv. Date',
                                value: _formatInvoiceDate(order.orderDate),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            pw.SizedBox(height: 14),

            // 3. Purchased Items Table (7 Columns: #, Item Description, Category, Qty, Price, Discount, Final Price)
            pw.Container(
              decoration: pw.BoxDecoration(
                borderRadius: const pw.BorderRadius.all(pw.Radius.circular(6)),
                border: pw.Border.all(color: _lightBlueBorder, width: 0.7),
              ),
              child: pw.Column(
                children: [
                  _buildSectionHeaderBanner('PURCHASED ITEMS'),
                  pw.Table(
                    border: pw.TableBorder(
                      horizontalInside: pw.BorderSide(color: _grayBorder, width: 0.5),
                      verticalInside: pw.BorderSide(color: _grayBorder, width: 0.4),
                    ),
                    columnWidths: const {
                      0: pw.FixedColumnWidth(24),    // #
                      1: pw.FlexColumnWidth(3.4),    // Item Description
                      2: pw.FlexColumnWidth(1.3),    // Category
                      3: pw.FixedColumnWidth(30),    // Qty
                      4: pw.FlexColumnWidth(1.7),    // Price (Original)
                      5: pw.FlexColumnWidth(1.7),    // Discount
                      6: pw.FlexColumnWidth(1.8),    // Final Price
                    },
                    children: [
                      // Table Column Headers
                      pw.TableRow(
                        decoration: pw.BoxDecoration(color: _lightBlueSurface),
                        children: [
                          _buildTableCell('#', isHeader: true, align: pw.TextAlign.center, fontSize: 7.5),
                          _buildTableCell('Item Description', isHeader: true, align: pw.TextAlign.left, fontSize: 7.5),
                          _buildTableCell('Category', isHeader: true, align: pw.TextAlign.center, fontSize: 7.5),
                          _buildTableCell('Qty', isHeader: true, align: pw.TextAlign.center, fontSize: 7.5),
                          _buildTableCell('Price', isHeader: true, align: pw.TextAlign.right, fontSize: 7.5),
                          _buildTableCell('Discount', isHeader: true, align: pw.TextAlign.right, fontSize: 7.5),
                          _buildTableCell('Final Price', isHeader: true, align: pw.TextAlign.right, fontSize: 7.5),
                        ],
                      ),
                      // Item Rows
                      ...List.generate(displayItems.length, (index) {
                        final item = displayItems[index];
                        final isAlt = index % 2 == 1;
                        return pw.TableRow(
                          decoration: pw.BoxDecoration(color: isAlt ? _rowAltBg : PdfColors.white),
                          children: [
                            _buildTableCell('${index + 1}', align: pw.TextAlign.center, fontSize: 7.8, textColor: _textMuted),
                            _buildTableCell(_sanitizePdfText(item.title), isBold: true, align: pw.TextAlign.left, fontSize: 8.0),
                            pw.Padding(
                              padding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 5.5),
                              child: pw.Center(
                                child: pw.Container(
                                  padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                  decoration: pw.BoxDecoration(
                                    color: _lightBlueSurface,
                                    borderRadius: const pw.BorderRadius.all(pw.Radius.circular(3)),
                                  ),
                                  child: pw.Text(
                                    item.category,
                                    style: pw.TextStyle(
                                      fontSize: 6.8,
                                      fontWeight: pw.FontWeight.bold,
                                      color: _royalBlue,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            _buildTableCell('${item.quantity}', align: pw.TextAlign.center, fontSize: 7.8),
                            _buildPriceCell(item.originalPrice, color: _textSecondary, fontSize: 7.8),
                            item.discountAmount > 0
                                ? _buildPriceCell(
                                    item.discountAmount,
                                    isNegative: true,
                                    color: _badgePaidText,
                                    fontWeight: pw.FontWeight.bold,
                                    fontSize: 7.6,
                                    subLabel: item.discountLabel,
                                  )
                                : _buildTableCell('-', align: pw.TextAlign.right, fontSize: 7.8, textColor: _textMuted),
                            _buildPriceCell(
                              item.finalPrice,
                              color: _navyPrimary,
                              fontWeight: pw.FontWeight.bold,
                              fontSize: 8.0,
                            ),
                          ],
                        );
                      }),
                      // Totals Footer Row
                      pw.TableRow(
                        decoration: pw.BoxDecoration(color: _totalsRowBg),
                        children: [
                          _buildTableCell('', fontSize: 7.5),
                          _buildTableCell('ITEMS TOTAL', isBold: true, fontSize: 7.6, textColor: _navyPrimary),
                          _buildTableCell('', fontSize: 7.5),
                          _buildTableCell(
                            '${displayItems.fold<int>(0, (s, i) => s + i.quantity)}',
                            isBold: true,
                            align: pw.TextAlign.center,
                            fontSize: 7.6,
                            textColor: _navyPrimary,
                          ),
                          _buildPriceCell(
                            tableTotalOriginal,
                            color: _navyPrimary,
                            fontWeight: pw.FontWeight.bold,
                            fontSize: 7.8,
                          ),
                          tableTotalDiscount > 0
                              ? _buildPriceCell(
                                  tableTotalDiscount,
                                  isNegative: true,
                                  color: _badgePaidText,
                                  fontWeight: pw.FontWeight.bold,
                                  fontSize: 7.8,
                                )
                              : _buildTableCell('-', align: pw.TextAlign.right, fontSize: 7.8, textColor: _textMuted),
                          _buildPriceCell(
                            tableTotalFinal,
                            color: _navyPrimary,
                            fontWeight: pw.FontWeight.bold,
                            fontSize: 8.2,
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),
            pw.SizedBox(height: 14),

            // 4. Optical Prescription (OD / OS) — ONLY shown when values exist & Detailed template selected
            if (includePrescription) ...[
              pw.Container(
                decoration: pw.BoxDecoration(
                  borderRadius: const pw.BorderRadius.all(pw.Radius.circular(6)),
                  border: pw.Border.all(color: _lightBlueBorder, width: 0.7),
                ),
                child: pw.Column(
                  children: [
                    _buildSectionHeaderBanner('OPTICAL PRESCRIPTION (Rx)', royalAccent: true),
                    pw.Table(
                      border: pw.TableBorder(
                        horizontalInside: pw.BorderSide(color: _grayBorder, width: 0.5),
                        verticalInside: pw.BorderSide(color: _grayBorder, width: 0.5),
                      ),
                      columnWidths: hasPd
                          ? const {
                              0: pw.FlexColumnWidth(2.8),
                              1: pw.FlexColumnWidth(1.6),
                              2: pw.FlexColumnWidth(1.6),
                              3: pw.FlexColumnWidth(1.6),
                              4: pw.FlexColumnWidth(1.6),
                              5: pw.FlexColumnWidth(1.5),
                            }
                          : const {
                              0: pw.FlexColumnWidth(3.0),
                              1: pw.FlexColumnWidth(1.9),
                              2: pw.FlexColumnWidth(1.9),
                              3: pw.FlexColumnWidth(1.9),
                              4: pw.FlexColumnWidth(1.9),
                            },
                      children: [
                        pw.TableRow(
                          decoration: pw.BoxDecoration(color: _lightBlueSurface),
                          children: [
                            _buildTableCell('Eye', isHeader: true, align: pw.TextAlign.left, fontSize: 7.5),
                            _buildTableCell('SPH', isHeader: true, align: pw.TextAlign.center, fontSize: 7.5),
                            _buildTableCell('CYL', isHeader: true, align: pw.TextAlign.center, fontSize: 7.5),
                            _buildTableCell('AXIS', isHeader: true, align: pw.TextAlign.center, fontSize: 7.5),
                            _buildTableCell('ADD', isHeader: true, align: pw.TextAlign.center, fontSize: 7.5),
                            if (hasPd) _buildTableCell('PD', isHeader: true, align: pw.TextAlign.center, fontSize: 7.5),
                          ],
                        ),
                        pw.TableRow(
                          decoration: const pw.BoxDecoration(color: PdfColors.white),
                          children: [
                            _buildTableCell('Right Eye (OD)', isBold: true, align: pw.TextAlign.left, fontSize: 8, textColor: _navyPrimary),
                            _buildTableCell(_formatOpticalPower(order.prescription!.rightEye.sph), align: pw.TextAlign.center, fontSize: 8),
                            _buildTableCell(_formatOpticalPower(order.prescription!.rightEye.cyl), align: pw.TextAlign.center, fontSize: 8),
                            _buildTableCell(_formatAxis(order.prescription!.rightEye.axis), align: pw.TextAlign.center, fontSize: 8),
                            _buildTableCell(_formatOpticalPower(order.prescription!.rightEye.add), align: pw.TextAlign.center, fontSize: 8),
                            if (hasPd) _buildTableCell(_formatOptionalValue(order.prescription!.rightEye.pd), align: pw.TextAlign.center, fontSize: 8),
                          ],
                        ),
                        pw.TableRow(
                          decoration: pw.BoxDecoration(color: _rowAltBg),
                          children: [
                            _buildTableCell('Left Eye (OS)', isBold: true, align: pw.TextAlign.left, fontSize: 8, textColor: _royalBlue),
                            _buildTableCell(_formatOpticalPower(order.prescription!.leftEye.sph), align: pw.TextAlign.center, fontSize: 8),
                            _buildTableCell(_formatOpticalPower(order.prescription!.leftEye.cyl), align: pw.TextAlign.center, fontSize: 8),
                            _buildTableCell(_formatAxis(order.prescription!.leftEye.axis), align: pw.TextAlign.center, fontSize: 8),
                            _buildTableCell(_formatOpticalPower(order.prescription!.leftEye.add), align: pw.TextAlign.center, fontSize: 8),
                            if (hasPd) _buildTableCell(_formatOptionalValue(order.prescription!.leftEye.pd), align: pw.TextAlign.center, fontSize: 8),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              pw.SizedBox(height: 14),
            ],

            // 5. Price Summary Card (Right-aligned) & Terms / Signature Section
            pw.Row(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                // Left: Terms & Conditions + Branding
                pw.Expanded(
                  flex: 6,
                  child: pw.Container(
                    padding: const pw.EdgeInsets.all(10),
                    decoration: pw.BoxDecoration(
                      color: _rowAltBg,
                      borderRadius: const pw.BorderRadius.all(pw.Radius.circular(6)),
                      border: pw.Border.all(color: _grayBorder, width: 0.6),
                    ),
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        pw.Text(
                          'TERMS & CONDITIONS',
                          style: pw.TextStyle(
                            fontSize: 7.5,
                            fontWeight: pw.FontWeight.bold,
                            color: _navyPrimary,
                            letterSpacing: 0.5,
                          ),
                        ),
                        pw.SizedBox(height: 4),
                        if (shop.invoiceTerms.trim().isNotEmpty) ...[
                          ..._sanitizePdfText(shop.invoiceTerms.trim()).split('\n').map(
                                (line) => pw.Padding(
                                  padding: const pw.EdgeInsets.only(bottom: 2),
                                  child: pw.Text(
                                    line.trim(),
                                    style: pw.TextStyle(fontSize: 7.2, color: _textSecondary),
                                  ),
                                ),
                              ),
                        ] else ...[
                          pw.Text(
                            '1. Goods once sold will not be taken back or exchanged.',
                            style: pw.TextStyle(fontSize: 7.2, color: _textSecondary),
                          ),
                          pw.SizedBox(height: 2),
                          pw.Text(
                            '2. Please verify prescription & frame fit before leaving.',
                            style: pw.TextStyle(fontSize: 7.2, color: _textSecondary),
                          ),
                          pw.SizedBox(height: 2),
                          pw.Text(
                            '3. Subject to local jurisdiction only.',
                            style: pw.TextStyle(fontSize: 7.2, color: _textSecondary),
                          ),
                        ],
                        if (summaryDiscount > 0) ...[
                          pw.SizedBox(height: 6),
                          pw.Container(
                            padding: const pw.EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                            decoration: pw.BoxDecoration(
                              color: _badgePaidBg,
                              borderRadius: const pw.BorderRadius.all(pw.Radius.circular(4)),
                              border: pw.Border.all(color: _successGreen, width: 0.5),
                            ),
                            child: pw.Row(
                              mainAxisSize: pw.MainAxisSize.min,
                              children: [
                                pw.Text(
                                  'You saved ',
                                  style: pw.TextStyle(
                                    fontSize: 7.2,
                                    fontWeight: pw.FontWeight.bold,
                                    color: _badgePaidText,
                                  ),
                                ),
                                _formatPrice(
                                  summaryDiscount,
                                  fontSize: 7.2,
                                  fontWeight: pw.FontWeight.bold,
                                  color: _badgePaidText,
                                ),
                                pw.Text(
                                  ' on this bill!',
                                  style: pw.TextStyle(
                                    fontSize: 7.2,
                                    fontWeight: pw.FontWeight.bold,
                                    color: _badgePaidText,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                pw.SizedBox(width: 14),
                // Right: Price Summary Card
                pw.Container(
                  width: 225,
                  decoration: pw.BoxDecoration(
                    color: PdfColors.white,
                    borderRadius: const pw.BorderRadius.all(pw.Radius.circular(6)),
                    border: pw.Border.all(color: _lightBlueBorder, width: 0.8),
                  ),
                  child: pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.stretch,
                    children: [
                      pw.Padding(
                        padding: const pw.EdgeInsets.fromLTRB(11, 9, 11, 4),
                        child: pw.Column(
                          children: [
                            _buildTotalLine(label: 'Subtotal', amount: summarySubtotal, fontSize: 8.2),
                            _buildTotalLine(
                              label: 'Total Discount',
                              amount: summaryDiscount,
                              isNegative: summaryDiscount > 0,
                              labelColor: summaryDiscount > 0 ? _badgePaidText : _textSecondary,
                              amountColor: summaryDiscount > 0 ? _badgePaidText : _textPrimary,
                              isBold: summaryDiscount > 0,
                              fontSize: 8.2,
                            ),
                            _buildTotalLine(
                              label: order.taxAmount > 0
                                  ? 'GST (${effectiveGstRate.toStringAsFixed(0)}%)'
                                  : 'GST (0%)',
                              amount: order.taxAmount,
                              fontSize: 8.2,
                            ),
                          ],
                        ),
                      ),
                      // Highlighted Total Amount Banner (Deep Navy Blue #082B68)
                      pw.Container(
                        padding: const pw.EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                        color: _navyPrimary,
                        child: pw.Row(
                          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                          crossAxisAlignment: pw.CrossAxisAlignment.center,
                          children: [
                            pw.Text(
                              'TOTAL AMOUNT',
                              style: pw.TextStyle(
                                fontSize: 9,
                                fontWeight: pw.FontWeight.bold,
                                color: PdfColors.white,
                                letterSpacing: 0.5,
                              ),
                            ),
                            _formatPrice(
                              order.netTotal,
                              fontSize: 11,
                              fontWeight: pw.FontWeight.bold,
                              color: PdfColors.white,
                            ),
                          ],
                        ),
                      ),
                      pw.Padding(
                        padding: const pw.EdgeInsets.fromLTRB(11, 6, 11, 9),
                        child: pw.Column(
                          children: [
                            _buildTotalLine(
                              label: 'Amount Paid',
                              amount: order.paidAmount,
                              amountColor: _badgePaidText,
                              isBold: true,
                              fontSize: 8.2,
                            ),
                            _buildTotalLine(
                              label: 'Balance Due',
                              amount: order.remainingAmount,
                              isBold: true,
                              labelColor: order.remainingAmount > 0 ? _statusUnpaidText : _badgePaidText,
                              amountColor: order.remainingAmount > 0 ? _statusUnpaidText : _badgePaidText,
                              fontSize: 8.4,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            pw.SizedBox(height: 18),

            // 6. Signature Row
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              children: [
                pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text(
                      'Thank You for Your Business!',
                      style: pw.TextStyle(
                        fontSize: 9.5,
                        fontWeight: pw.FontWeight.bold,
                        color: _navyPrimary,
                      ),
                    ),
                    pw.SizedBox(height: 2),
                    pw.Text(
                      '$resolvedShopName${shop.phone.trim().isNotEmpty ? '  |  ${shop.phone.trim()}' : ''}',
                      style: pw.TextStyle(fontSize: 7.5, color: _textMuted),
                    ),
                  ],
                ),
                pw.Container(
                  width: 165,
                  child: pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.center,
                    children: [
                      pw.Text(
                        'For $resolvedShopName',
                        style: pw.TextStyle(
                          fontSize: 7.5,
                          fontWeight: pw.FontWeight.bold,
                          color: _navyPrimary,
                        ),
                        textAlign: pw.TextAlign.center,
                      ),
                      pw.SizedBox(height: 24),
                      pw.Container(height: 0.7, width: 150, color: _navyPrimary),
                      pw.SizedBox(height: 3),
                      pw.Text(
                        'Authorized Signature',
                        style: pw.TextStyle(fontSize: 7.5, color: _textSecondary),
                        textAlign: pw.TextAlign.center,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ];
        },
      ),
    );

    final bytes = await pdf.save();

    // Cache the freshly generated bytes with its fingerprint
    final key = _buildCacheKey(shop.shopId, order.id, template);
    String? localFilePath;
    if (!kIsWeb) {
      try {
        final sanitizedNumber = order.invoiceNumber.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_');
        final filename = 'Invoice_${shop.shopId}_${template.name}_$sanitizedNumber.pdf';
        final tempDir = io.Directory.systemTemp;
        final sep = io.Platform.pathSeparator;
        final file = io.File('${tempDir.path}$sep$filename');
        file.writeAsBytesSync(bytes, flush: true);
        localFilePath = file.path;
      } catch (_) {
        // Fall back gracefully if file write fails
      }
    }

    _pdfCache[key] = CachedPdfRecord(
      shopId: shop.shopId,
      orderId: order.id,
      invoiceNumber: order.invoiceNumber,
      template: template,
      fingerprint: computeFingerprint(
        shop: shop,
        order: order,
        customer: customer,
        template: template,
      ),
      bytes: bytes,
      filePath: localFilePath,
      cachedAt: DateTime.now(),
    );

    return bytes;
  }

  static String _formatDate(DateTime dt) {
    return '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';
  }

  /// High-performance export of Sales Records for a historical period to PDF.
  /// Includes shop branding, report title, period in header, executive totals,
  /// and full spreadsheet records table without a date column.
  static Future<Uint8List> generateSalesRecordsReportPdf({
    required ShopProfileModel shop,
    required String periodTitle,
    required List<OrderModel> orders,
  }) async {
    final pdf = pw.Document();
    final safePeriodTitle = periodTitle.replaceAll('—', '-').replaceAll('–', '-');

    final validOrders = orders.where((o) => !o.isCancelled && o.paymentStatus != PaymentStatus.refunded).toList();
    final totalSales = validOrders.fold(0.0, (sum, o) => sum + o.netTotal);
    final totalPaid = orders.fold(0.0, (sum, o) => sum + o.paidAmount);
    final totalRemaining = orders.where((o) => !o.isCancelled).fold(0.0, (sum, o) => sum + o.remainingAmount);

    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4.landscape,
        margin: const pw.EdgeInsets.all(26),
        build: (pw.Context context) {
          return [
            // Report Header
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text(
                      shop.shopName.isEmpty ? 'Optical Shop' : shop.shopName,
                      style: pw.TextStyle(fontSize: 15, fontWeight: pw.FontWeight.bold, color: _darkBlue),
                    ),
                    if (shop.address.isNotEmpty)
                      pw.Padding(
                        padding: const pw.EdgeInsets.only(top: 2),
                        child: pw.Text(shop.address, style: pw.TextStyle(fontSize: 8, color: _textSecondary)),
                      ),
                    if (shop.phone.isNotEmpty)
                      pw.Padding(
                        padding: const pw.EdgeInsets.only(top: 1),
                        child: pw.Text('Contact: ${shop.phone}', style: pw.TextStyle(fontSize: 8, color: _textSecondary)),
                      ),
                  ],
                ),
                pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Container(
                      padding: const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                      decoration: pw.BoxDecoration(
                        color: _lightBlueBg,
                        borderRadius: const pw.BorderRadius.all(pw.Radius.circular(4)),
                        border: pw.Border.all(color: _lightBlueBorder, width: 0.8),
                      ),
                      child: pw.Text(
                        'SALES RECORDS REPORT',
                        style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: _navyAccent),
                      ),
                    ),
                    pw.SizedBox(height: 3),
                    pw.Text(
                      'Period: $safePeriodTitle',
                      style: pw.TextStyle(fontSize: 9.5, fontWeight: pw.FontWeight.bold, color: _textPrimary),
                    ),
                    pw.Text(
                      'Generated: ${_formatDate(DateTime.now())} (Asia/Kolkata)',
                      style: pw.TextStyle(fontSize: 7.5, color: _textMuted),
                    ),
                  ],
                ),
              ],
            ),
            pw.SizedBox(height: 10),
            pw.Divider(color: _grayBorder, thickness: 0.8),
            pw.SizedBox(height: 8),

            // Financial Summary Metrics Box
            pw.Container(
              padding: const pw.EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: pw.BoxDecoration(
                color: PdfColor.fromHex('#F8FAFC'),
                borderRadius: const pw.BorderRadius.all(pw.Radius.circular(5)),
                border: pw.Border.all(color: _grayBorder, width: 0.8),
              ),
              child: pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceAround,
                children: [
                  _buildKpiPdfCell('TOTAL SALES', totalSales, isCurrency: true),
                  _buildKpiPdfCell('AMOUNT PAID', totalPaid, isCurrency: true),
                  _buildKpiPdfCell('BALANCE DUE', totalRemaining, isCurrency: true),
                  _buildKpiPdfCell('TOTAL INVOICES', validOrders.length.toDouble(), isCurrency: false),
                ],
              ),
            ),
            pw.SizedBox(height: 12),

            // Spreadsheet Records Table (NO Date column)
            if (orders.isEmpty)
              pw.Container(
                padding: const pw.EdgeInsets.all(20),
                alignment: pw.Alignment.center,
                child: pw.Text('No sales records found for this period.', style: pw.TextStyle(color: _textSecondary, fontSize: 9)),
              )
            else
              pw.Table(
                border: pw.TableBorder.all(color: _grayBorder, width: 0.5),
                columnWidths: const {
                  0: pw.FlexColumnWidth(1.4), // Invoice No.
                  1: pw.FlexColumnWidth(2.0), // Customer Name
                  2: pw.FlexColumnWidth(1.4), // Mobile
                  3: pw.FlexColumnWidth(3.0), // Purchased Items
                  4: pw.FlexColumnWidth(1.4), // Total Amount
                  5: pw.FlexColumnWidth(1.4), // Amount Paid
                  6: pw.FlexColumnWidth(1.4), // Balance Due
                  7: pw.FlexColumnWidth(1.4), // Payment Status
                },
                children: [
                  // Table Header
                  pw.TableRow(
                    decoration: pw.BoxDecoration(color: _lightBlueBg),
                    children: [
                      _buildReportHeaderCell('INVOICE NO.'),
                      _buildReportHeaderCell('CUSTOMER NAME'),
                      _buildReportHeaderCell('MOBILE'),
                      _buildReportHeaderCell('PURCHASED ITEMS'),
                      _buildReportHeaderCell('TOTAL AMOUNT', align: pw.TextAlign.right),
                      _buildReportHeaderCell('AMOUNT PAID', align: pw.TextAlign.right),
                      _buildReportHeaderCell('BALANCE DUE', align: pw.TextAlign.right),
                      _buildReportHeaderCell('STATUS', align: pw.TextAlign.center),
                    ],
                  ),
                  // Table Rows
                  ...orders.map((o) {
                    final itemsSummary = o.items.isNotEmpty
                        ? o.items.map((i) => i.title).join(', ')
                        : [o.frameName, o.lensName].where((s) => s.isNotEmpty).join(' + ');

                    return pw.TableRow(
                      decoration: o.isCancelled
                          ? pw.BoxDecoration(color: PdfColor.fromHex('#FEF2F2'))
                          : const pw.BoxDecoration(),
                      children: [
                        _buildReportItemCell(o.invoiceNumber, isBold: true, color: _navyAccent),
                        _buildReportItemCell(o.customerName),
                        _buildReportItemCell(o.customerPhone),
                        _buildReportItemCell(itemsSummary.isEmpty ? 'General Sale' : itemsSummary),
                        _buildReportCurrencyCell(o.netTotal),
                        _buildReportCurrencyCell(o.paidAmount),
                        _buildReportCurrencyCell(o.remainingAmount, color: o.remainingAmount > 0 ? PdfColor.fromHex('#B45309') : null),
                        _buildReportStatusCell(o),
                      ],
                    );
                  }),
                  // Summary Totals Row
                  pw.TableRow(
                    decoration: pw.BoxDecoration(color: PdfColor.fromHex('#F1F5F9')),
                    children: [
                      _buildReportItemCell('TOTAL (${validOrders.length} Invoices)', isBold: true),
                      _buildReportItemCell(''),
                      _buildReportItemCell(''),
                      _buildReportItemCell(''),
                      _buildReportCurrencyCell(totalSales, isBold: true),
                      _buildReportCurrencyCell(totalPaid, isBold: true),
                      _buildReportCurrencyCell(totalRemaining, isBold: true),
                      _buildReportItemCell(''),
                    ],
                  ),
                ],
              ),
          ];
        },
      ),
    );

    return await pdf.save();
  }

  static pw.Widget _buildKpiPdfCell(String label, double value, {required bool isCurrency}) {
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.center,
      children: [
        pw.Text(
          label,
          style: pw.TextStyle(fontSize: 7.5, fontWeight: pw.FontWeight.bold, color: _textSecondary),
        ),
        pw.SizedBox(height: 2),
        if (isCurrency)
          _formatPrice(value, fontSize: 10, fontWeight: pw.FontWeight.bold, color: _darkBlue)
        else
          pw.Text(
            value.toInt().toString(),
            style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: _darkBlue),
          ),
      ],
    );
  }

  static pw.Widget _buildReportHeaderCell(String text, {pw.TextAlign align = pw.TextAlign.left}) {
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 5),
      child: pw.Text(
        text,
        style: pw.TextStyle(fontSize: 7.5, fontWeight: pw.FontWeight.bold, color: _navyAccent),
        textAlign: align,
      ),
    );
  }

  static pw.Widget _buildReportItemCell(String text, {bool isBold = false, PdfColor? color}) {
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 4.5),
      child: pw.Text(
        text,
        style: pw.TextStyle(
          fontSize: 7.5,
          fontWeight: isBold ? pw.FontWeight.bold : pw.FontWeight.normal,
          color: color ?? _textPrimary,
        ),
      ),
    );
  }

  static pw.Widget _buildReportCurrencyCell(double amount, {bool isBold = false, PdfColor? color}) {
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 4.5),
      child: pw.Align(
        alignment: pw.Alignment.centerRight,
        child: _formatPrice(
          amount,
          fontSize: 7.5,
          fontWeight: isBold ? pw.FontWeight.bold : pw.FontWeight.normal,
          color: color ?? _textPrimary,
        ),
      ),
    );
  }

  static pw.Widget _buildReportStatusCell(OrderModel o) {
    String label;
    PdfColor bg;
    PdfColor text;
    if (o.isCancelled) {
      label = 'CANCELLED';
      bg = PdfColor.fromHex('#FEE2E2');
      text = PdfColor.fromHex('#991B1B');
    } else if (o.paymentStatus == PaymentStatus.paid) {
      label = 'PAID';
      bg = _statusPaidBg;
      text = _statusPaidText;
    } else if (o.paymentStatus == PaymentStatus.partiallyPaid) {
      label = 'PARTIAL';
      bg = _statusPartialBg;
      text = _statusPartialText;
    } else if (o.paymentStatus == PaymentStatus.refundPending || o.pendingRefundAmount > 0) {
      label = 'REFUND PENDING';
      bg = _statusPartialBg;
      text = _statusPartialText;
    } else {
      label = 'UNPAID';
      bg = _statusUnpaidBg;
      text = _statusUnpaidText;
    }

    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 4),
      child: pw.Center(
        child: pw.Container(
          padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 2),
          decoration: pw.BoxDecoration(
            color: bg,
            borderRadius: const pw.BorderRadius.all(pw.Radius.circular(3)),
          ),
          child: pw.Text(
            label,
            style: pw.TextStyle(fontSize: 6.5, fontWeight: pw.FontWeight.bold, color: text),
          ),
        ),
      ),
    );
  }
}
