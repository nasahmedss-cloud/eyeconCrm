import crypto from 'node:crypto';
import { User } from './user.model.js';
import { Shop } from '../shops/shop.model.js';
import { Session } from '../sessions/session.model.js';
import { PasswordReset } from '../auth/password-reset.model.js';
import { StaffEmailVerification } from './staff-email-verification.model.js';
import { AppError } from '../../utils/app-error.js';
import { hashPassword, verifyPassword } from '../../utils/password.js';
import { verifyEmailDomainMx } from '../../utils/email-domain.js';
import { sendStaffVerificationEmail, sendPasswordResetEmail } from '../../utils/mailer.js';

const STAFF_OTP_TTL_MINUTES = 10;
const STAFF_TOKEN_TTL_MINUTES = 15;
const MAX_STAFF_OTP_ATTEMPTS = 5;

function _sha256Hex(value) {
  return crypto.createHash('sha256').update(value).digest('hex');
}

function _timingSafeHexEqual(aHex, bHex) {
  const a = Buffer.from(aHex, 'hex');
  const b = Buffer.from(bHex, 'hex');
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

export class UserService {
  async listShopUsers(shopId) {
    return User.find({ shopId }).select('-passwordHash').sort({ createdAt: -1 });
  }

  async getUserById(userId, shopId) {
    const user = await User.findOne({ _id: userId, shopId }).select('-passwordHash');
    if (!user) {
      throw AppError.notFound('User not found in this shop.', 'USER_NOT_FOUND');
    }
    return user;
  }

  /**
   * Validates domain MX records, ensures no duplicate user exists, and sends a
   * 6-digit verification OTP to the prospective staff/manager's inbox.
   */
  async sendStaffEmailOtp(shopId, { email, name = '' }) {
    const normalizedEmail = email.toLowerCase().trim();
    const existing = await User.findOne({ email: normalizedEmail });
    if (existing) {
      throw AppError.conflict('A user with this email address already exists.', 'EMAIL_EXISTS');
    }

    await verifyEmailDomainMx(normalizedEmail);

    const shop = await Shop.findById(shopId).select('name');
    const now = new Date();
    await StaffEmailVerification.updateMany(
      { shopId, email: normalizedEmail, consumedAt: null },
      { $set: { consumedAt: now } }
    );

    const otp = String(crypto.randomInt(100000, 1000000));
    const otpHash = _sha256Hex(`staff-otp:${shopId}:${normalizedEmail}:${otp}`);
    const expiresAt = new Date(Date.now() + STAFF_OTP_TTL_MINUTES * 60 * 1000);

    await StaffEmailVerification.create({
      shopId,
      email: normalizedEmail,
      otpHash,
      expiresAt,
    });

    const delivery = await sendStaffVerificationEmail({
      to: normalizedEmail,
      name,
      shopName: shop?.name || 'your optical shop',
      otp,
      expiresInMinutes: STAFF_OTP_TTL_MINUTES,
    });

    return {
      email: normalizedEmail,
      delivered: delivery.delivered,
      mode: delivery.mode,
      expiresInMinutes: STAFF_OTP_TTL_MINUTES,
    };
  }

  /**
   * Verifies the 6-digit OTP and returns a short-lived verification token
   * bound to the shop and verified email address.
   */
  async verifyStaffEmailOtp(shopId, { email, otp }) {
    const normalizedEmail = email.toLowerCase().trim();
    const record = await StaffEmailVerification.findOne({
      shopId,
      email: normalizedEmail,
      consumedAt: null,
      expiresAt: { $gt: new Date() },
    }).sort({ createdAt: -1 });

    if (!record) {
      throw AppError.badRequest(
        'Invalid or expired verification code. Please send a new OTP.',
        'INVALID_EMAIL_OTP'
      );
    }

    if (record.attempts >= MAX_STAFF_OTP_ATTEMPTS) {
      record.consumedAt = new Date();
      await record.save();
      throw AppError.badRequest(
        'Too many invalid OTP attempts. Please request a new code.',
        'EMAIL_OTP_LOCKED'
      );
    }

    const expectedHash = _sha256Hex(`staff-otp:${shopId}:${normalizedEmail}:${otp.trim()}`);
    if (!_timingSafeHexEqual(record.otpHash, expectedHash)) {
      record.attempts += 1;
      await record.save();
      throw AppError.badRequest(
        'Invalid verification code. Please check the code sent to the staff email.',
        'INVALID_EMAIL_OTP'
      );
    }

    const verificationToken = crypto.randomBytes(32).toString('hex');
    record.verificationTokenHash = _sha256Hex(
      `staff-token:${shopId}:${normalizedEmail}:${verificationToken}`
    );
    record.verifiedAt = new Date();
    record.expiresAt = new Date(Date.now() + STAFF_TOKEN_TTL_MINUTES * 60 * 1000);
    await record.save();

    return {
      verified: true,
      email: normalizedEmail,
      verificationToken,
    };
  }

  async createShopStaff(
    shopId,
    { name, email, password, role, mobile, firebaseUid, emailVerificationToken }
  ) {
    const normalizedEmail = email.toLowerCase().trim();
    const existing = await User.findOne({ email: normalizedEmail });
    if (existing) {
      throw AppError.conflict('A user with this email address already exists.', 'EMAIL_EXISTS');
    }

    await verifyEmailDomainMx(normalizedEmail);

    let emailVerified = false;
    if (emailVerificationToken) {
      const tokenHash = _sha256Hex(
        `staff-token:${shopId}:${normalizedEmail}:${emailVerificationToken}`
      );
      const verification = await StaffEmailVerification.findOneAndUpdate(
        {
          shopId,
          email: normalizedEmail,
          verificationTokenHash: tokenHash,
          verifiedAt: { $ne: null },
          consumedAt: null,
          expiresAt: { $gt: new Date() },
        },
        { $set: { consumedAt: new Date() } },
        { new: true }
      );
      if (!verification) {
        throw AppError.badRequest(
          'Email verification expired or invalid. Please re-verify the staff email with OTP.',
          'INVALID_EMAIL_VERIFICATION'
        );
      }
      emailVerified = true;
    }

    const passwordHash = password ? await hashPassword(password) : null;
    const userData = {
      name,
      email: normalizedEmail,
      passwordHash,
      role: role || 'staff',
      shopId,
      mobile: mobile || '',
      isActive: true,
      emailVerified,
    };
    if (firebaseUid) {
      userData.firebaseUid = firebaseUid;
    }
    const user = await User.create(userData);

    return {
      id: user._id,
      name: user.name,
      email: user.email,
      role: user.role,
      mobile: user.mobile,
      isActive: user.isActive,
      emailVerified: user.emailVerified,
      createdAt: user.createdAt,
    };
  }

  async updateOwnProfile(userId, { name, mobile }) {
    const update = {};
    if (name) update.name = name;
    if (mobile !== undefined) update.mobile = mobile;

    const user = await User.findByIdAndUpdate(userId, { $set: update }, { new: true }).select(
      '-passwordHash'
    );
    if (!user) {
      throw AppError.notFound('User not found.', 'USER_NOT_FOUND');
    }
    return user;
  }

  async setUserStatus(userId, shopId, isActive, requestingUserId) {
    if (String(userId) === String(requestingUserId)) {
      throw AppError.badRequest('You cannot deactivate your own account.', 'SELF_DEACTIVATION_PROHIBITED');
    }

    const user = await User.findOneAndUpdate(
      { _id: userId, shopId },
      { $set: { isActive } },
      { new: true }
    ).select('-passwordHash');

    if (!user) {
      throw AppError.notFound('User not found in this shop.', 'USER_NOT_FOUND');
    }

    return user;
  }

  /**
   * Owner-only update for a Staff or Manager account within the same shop.
   * Supports updating name, mobile, role, active status, and optional password reset.
   * Revokes active sessions when password is reset or account is disabled.
   */
  async updateTeamMemberByOwner(userId, shopId, updateData, requestingUserId) {
    const user = await User.findOne({ _id: userId, shopId });
    if (!user) {
      throw AppError.notFound('User not found in this shop.', 'USER_NOT_FOUND');
    }

    if (String(user._id) === String(requestingUserId)) {
      throw AppError.badRequest(
        'Use profile settings to edit your own owner account.',
        'OWNER_SELF_EDIT_DISALLOWED'
      );
    }

    if (user.role === 'owner') {
      throw AppError.forbidden(
        'Owner accounts cannot be modified through staff management.',
        'OWNER_EDIT_FORBIDDEN'
      );
    }

    let shouldRevokeSessions = false;
    if (updateData.name !== undefined) {
      user.name = updateData.name.trim();
    }
    if (updateData.email !== undefined) {
      const normalizedEmail = updateData.email.toLowerCase().trim();
      if (normalizedEmail !== user.email) {
        const existingEmailUser = await User.findOne({
          email: normalizedEmail,
          _id: { $ne: user._id },
        });
        if (existingEmailUser) {
          throw AppError.conflict(
            'Another user with this email address already exists.',
            'EMAIL_EXISTS'
          );
        }
        user.email = normalizedEmail;
        user.emailVerified = true; // Owner-verified edit
        shouldRevokeSessions = true;
      }
    }
    if (updateData.mobile !== undefined) {
      user.mobile = updateData.mobile.trim();
    }
    if (updateData.role !== undefined) {
      user.role = updateData.role;
    }

    if (updateData.isActive !== undefined) {
      user.isActive = updateData.isActive;
      if (!updateData.isActive) {
        shouldRevokeSessions = true;
      }
    }

    let passwordResetApplied = false;
    if (updateData.newPassword) {
      user.passwordHash = await hashPassword(updateData.newPassword);
      passwordResetApplied = true;
      shouldRevokeSessions = true;
    }

    await user.save();

    if (shouldRevokeSessions) {
      await Session.updateMany(
        { userId: user._id, revokedAt: null },
        { $set: { revokedAt: new Date() } }
      );
    }

    return {
      id: user._id,
      name: user.name,
      email: user.email,
      role: user.role,
      mobile: user.mobile,
      isActive: user.isActive,
      emailVerified: user.emailVerified,
      passwordResetApplied,
      createdAt: user.createdAt,
    };
  }

  /**
   * Owner-triggered Forgot Password OTP email sent to a Staff/Manager via Brevo.
   */
  async sendTeamMemberPasswordResetOtp(userId, shopId, requestingUserId) {
    const user = await User.findOne({ _id: userId, shopId });
    if (!user) {
      throw AppError.notFound('User not found in this shop.', 'USER_NOT_FOUND');
    }

    if (user.role === 'owner' && String(user._id) !== String(requestingUserId)) {
      throw AppError.forbidden(
        'Cannot send a password reset OTP for another owner account.',
        'OWNER_RESET_FORBIDDEN'
      );
    }

    if (!user.isActive) {
      throw AppError.badRequest(
        'This account is disabled. Enable it before sending a password reset OTP.',
        'ACCOUNT_DEACTIVATED'
      );
    }

    const normalizedEmail = user.email.toLowerCase().trim();
    await PasswordReset.updateMany(
      { email: normalizedEmail, usedAt: null },
      { $set: { usedAt: new Date() } }
    );

    const otp = String(crypto.randomInt(100000, 1000000));
    const otpHash = _sha256Hex(`${normalizedEmail}:${otp}`);
    const expiresAt = new Date(Date.now() + STAFF_OTP_TTL_MINUTES * 60 * 1000);

    await PasswordReset.create({
      userId: user._id,
      email: normalizedEmail,
      otpHash,
      expiresAt,
    });

    const delivery = await sendPasswordResetEmail({
      to: normalizedEmail,
      name: user.name,
      otp,
      expiresInMinutes: STAFF_OTP_TTL_MINUTES,
    });

    return {
      email: normalizedEmail,
      delivered: delivery.delivered,
      mode: delivery.mode,
      expiresInMinutes: STAFF_OTP_TTL_MINUTES,
    };
  }

  async changePassword(userId, { currentPassword, newPassword }) {
    const user = await User.findById(userId);
    if (!user) {
      throw AppError.notFound('User not found.', 'USER_NOT_FOUND');
    }

    const isMatch = await verifyPassword(user.passwordHash, currentPassword);
    if (!isMatch) {
      throw AppError.badRequest('Current password provided is incorrect.', 'INVALID_CURRENT_PASSWORD');
    }

    user.passwordHash = await hashPassword(newPassword);
    await user.save();

    return { message: 'Password updated successfully.' };
  }
}

export const userService = new UserService();
export default userService;
