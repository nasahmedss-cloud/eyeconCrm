import mongoose from 'mongoose';
import env from './env.js';
import logger from './logger.js';

/**
 * Sanitizes MongoDB connection URI for safe logging (removes user:pass credentials)
 * @param {string} uri
 * @returns {string} Sanitized URI
 */
export const sanitizeMongoUri = (uri) => {
  if (!uri) return '';
  return uri.replace(/\/\/(.*?)@/, '//*****:*****@');
};

let connectionPromise = null;
let indexesMigrated = false;

/**
 * Connect to dedicated MongoDB instance with connection caching.
 * Reuses an existing active connection or in-flight connection promise.
 */
export const connectDatabase = async () => {
  // Reuse active connection if already connected
  if (mongoose.connection.readyState === 1) {
    return mongoose.connection;
  }

  // Reuse in-flight connection attempt to avoid duplicate pools
  if (connectionPromise) {
    return connectionPromise;
  }

  const uri = env.MONGODB_URI;
  const safeUri = sanitizeMongoUri(uri);

  connectionPromise = (async () => {
    try {
      logger.info({ uri: safeUri }, 'Connecting to dedicated MongoDB instance...');

      await mongoose.connect(uri, {
        serverSelectionTimeoutMS: 15000,
        connectTimeoutMS: 20000,
        maxPoolSize: 20,
        minPoolSize: 2,
      });

      logger.info('✅ Successfully connected to MongoDB database');

      // Ensure customer collection indexes have proper partialFilterExpression once per process
      if (!indexesMigrated) {
        try {
          const { migrateCustomerIndexes } = await import('../../scripts/migrate-customer-indexes.js');
          await migrateCustomerIndexes();
          indexesMigrated = true;
        } catch (idxErr) {
          logger.warn({ err: idxErr.message }, 'Notice during customer index verification');
        }
      }

      return mongoose.connection;
    } catch (error) {
      connectionPromise = null;
      logger.error({ err: error.message }, '❌ Failed to connect to MongoDB');
      throw error;
    }
  })();

  return connectionPromise;
};

/**
 * Check if MongoDB connection is active and healthy
 * readyState: 0 = disconnected, 1 = connected, 2 = connecting, 3 = disconnecting
 * @returns {boolean}
 */
export const isDatabaseConnected = () => {
  return mongoose.connection.readyState === 1;
};

/**
 * Gracefully close MongoDB connection
 */
export const disconnectDatabase = async () => {
  connectionPromise = null;
  if (mongoose.connection.readyState !== 0) {
    logger.info('Closing MongoDB connection...');
    await mongoose.disconnect();
    logger.info('MongoDB connection closed.');
  }
};

// Listen to connection lifecycle events
mongoose.connection.on('disconnected', () => {
  connectionPromise = null;
  logger.warn('MongoDB connection lost / disconnected.');
});

mongoose.connection.on('reconnected', () => {
  logger.info('MongoDB connection re-established.');
});

mongoose.connection.on('error', (err) => {
  logger.error({ err: err.message }, 'MongoDB connection error occurred.');
});

export default {
  connectDatabase,
  disconnectDatabase,
  isDatabaseConnected,
  sanitizeMongoUri,
};
