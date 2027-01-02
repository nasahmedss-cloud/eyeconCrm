import cors from 'cors';
import env from './env.js';
import logger from './logger.js';
import { AppError } from '../utils/app-error.js';

/**
 * OptiManager CORS Configuration
 * Allows configuring specific trusted origins or wildcard for development.
 */
export const configureCors = () => {
  const configuredOrigins = env.CORS_ORIGINS
    ? env.CORS_ORIGINS.split(',')
        .map((origin) => origin.trim().replace(/\/+$/, ''))
        .filter(Boolean)
    : [];

  // Always allow the live Render backend origin alongside configured frontend origins.
  // Note: Remove '*' from Render's CORS_ORIGINS env var once production origins are locked down.
  const allowedOrigins = Array.from(
    new Set([
      ...configuredOrigins,
      'https://eyeconcrm.onrender.com',
      'https://eyeconcrm.nas-ahmedss.workers.dev',
    ])
  );

  return cors({
    origin: (origin, callback) => {
      // Allow requests with no origin (e.g. mobile apps, curl, server-to-server)
      if (!origin) {
        return callback(null, true);
      }

      const normalizedOrigin = origin.replace(/\/+$/, '');
      if (allowedOrigins.includes('*') || allowedOrigins.includes(normalizedOrigin)) {
        return callback(null, true);
      }

      logger.warn({ origin: normalizedOrigin }, 'Blocked request by CORS policy');
      return callback(
        AppError.forbidden(
          `Origin '${normalizedOrigin}' is not allowed by CORS policy.`,
          'CORS_NOT_ALLOWED'
        ),
        false
      );
    },
    credentials: true,
    methods: ['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'OPTIONS'],
    allowedHeaders: ['Content-Type', 'Authorization', 'X-Request-Id', 'X-Setup-Secret', 'Accept'],
    exposedHeaders: ['X-Request-Id'],
    maxAge: 86400, // 24 hours preflight cache
  });
};

export default configureCors;
