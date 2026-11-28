// server.js (fixed)
import express from 'express';
import mongoose from 'mongoose';
import cors from 'cors';
import dotenv from 'dotenv';
import cookieParser from 'cookie-parser';
import path from 'path';
import fs from 'fs';
import { fileURLToPath } from 'url';
import authRoutes from './routes/authRoute.js';
import fileRoutes from './routes/fileRoute.js';
import geminiRoutes from './routes/geminiRoute.js';
import { Server } from 'socket.io';
import jwt from 'jsonwebtoken';
import User from './models/UserModel.js';
import { deleteAllFiles } from './controllers/fileController.js';

const app = express();
dotenv.config();

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PORT = process.env.PORT || 5000;

// Resolve static public directory (Docker /app/public, or local)
const publicPath = fs.existsSync(path.resolve('public'))
  ? path.resolve('public')
  : path.join(__dirname, 'public');

// 1. Serve static frontend assets FIRST before body parsing & CORS
if (fs.existsSync(publicPath)) {
  app.use(express.static(publicPath));
}

app.use(express.json());
app.use(cookieParser());
app.use(cors({
  origin: (origin, callback) => {
    // Allow requests with no origin (e.g. same-origin direct requests, curl, mobile apps)
    if (!origin) return callback(null, true);

    const allowedOrigins = [
      "http://localhost:5173",
      "http://localhost:5174",
      "http://localhost:5000",
      `http://localhost:${PORT}`,
      "http://127.0.0.1:5000",
      `http://127.0.0.1:${PORT}`,
      "https://convospace-mu.vercel.app",
      "null",
      ...(process.env.FRONTEND_URL ? [process.env.FRONTEND_URL] : []),
      ...(process.env.CLIENT_URL ? [process.env.CLIENT_URL] : [])
    ];

    const isAllowed =
      allowedOrigins.includes(origin) ||
      /^http:\/\/localhost(:\d+)?$/.test(origin) ||
      /^http:\/\/127\.0\.0\.1(:\d+)?$/.test(origin);

    if (isAllowed) {
      callback(null, true);
    } else {
      // Do NOT pass Error object (new Error) to avoid crashing Express into 500
      callback(null, false);
    }
  },
  methods: ["GET", "POST", "PUT", "DELETE"],
  allowedHeaders: ["Content-Type", "Authorization"],
  credentials: true,
}));

const connectDB = async () => {
  try {
    await mongoose.connect(process.env.MONGO_URL, {});
    console.log("MongoDB connected");
  } catch (error) {
    console.error("MongoDB connection failed:", error.message);
    process.exit(1);
  }
};

connectDB();

// API Routes
app.use('/', authRoutes);
app.use('/gemini', geminiRoutes);
app.use('/', fileRoutes);

// Health check endpoint for AWS ECS / ALB
app.get('/health', (req, res) => {
  res.status(200).json({ status: 'UP', timestamp: new Date() });
});

// SPA Fallback: Serve React index.html for frontend client routes and page refreshes
// Excludes static assets so missing assets return 404 rather than HTML
app.use((req, res, next) => {
  if (req.method === 'GET' && !req.path.startsWith('/assets/') && req.accepts('html')) {
    const indexPath = path.join(publicPath, 'index.html');
    if (fs.existsSync(indexPath)) {
      return res.sendFile(indexPath);
    }
  }
  next();
});

// Fallback for API routes that do not match
app.get('/', (req, res) => {
  res.send('API is running...');
});

const server = app.listen(PORT, () => {
  console.log(`Server is running on port ${PORT}`);
});

const io = new Server(server, {
  cors: {
    origin: "*",
    methods: ["GET", "POST"],
    credentials: true,
  }
});

// Make io accessible in routes if needed
app.set('io', io);

const emailtoSocketIdMap = new Map();
const socketIdToEmailMap = new Map();
const roomUsers = new Map(); // Track users per room
const activeRooms = new Set(); // Track active rooms/meetings
const roomCleanupTimers = new Map(); // Grace period timers for empty rooms

io.on("connection", async (socket) => {
  console.log('Socket connected:', socket.id);

  const token = socket.handshake.auth?.token;
  if (!token) {
    console.warn('No token provided — disconnecting socket:', socket.id);
    socket.disconnect();
    return;
  }
  try {
    const decoded = jwt.verify(token, process.env.JWT_SECRET);
    const user = await User.findById(decoded.userId);
    if (!user) {
      console.warn('Invalid user in token — disconnecting:', socket.id);
      socket.disconnect();
      return;
    }
    socket.user = user;
  } catch (err) {
    console.warn('Token verify failed — disconnecting:', socket.id, err.message);
    socket.disconnect();
    return;
  }

  socket.on("room:join", (data) => {
    const { room } = data;
    const email = socket.user.email;

    // Cancel pending room cleanup if user is rejoining (e.g. page refresh)
    if (roomCleanupTimers.has(room)) {
      clearTimeout(roomCleanupTimers.get(room));
      roomCleanupTimers.delete(room);
      console.log(`Cancelled room cleanup timer for room: ${room}`);
    }

    // Check if socket is already in the room
    if (roomUsers.has(room) && roomUsers.get(room).has(socket.id)) {
      io.to(socket.id).emit("room:join", { email, room });
      return;
    }

    // Handle user reconnect / page refresh: replace old socket for this user
    if (roomUsers.has(room)) {
      const usersInRoom = roomUsers.get(room);
      for (const oldUserId of Array.from(usersInRoom)) {
        const userEmail = socketIdToEmailMap.get(oldUserId);
        if (userEmail === email && oldUserId !== socket.id) {
          console.log(`User ${email} reconnected: replacing old socket ${oldUserId} with ${socket.id}`);
          usersInRoom.delete(oldUserId);
          socket.to(room).emit('user:left', { id: oldUserId });
          socketIdToEmailMap.delete(oldUserId);
          const oldSocket = io.sockets.sockets.get(oldUserId);
          if (oldSocket) {
            oldSocket.leave(room);
          }
        }
      }
    }

    // New room -> mark active
    if (!roomUsers.has(room)) {
      activeRooms.add(room);
    } else if (!activeRooms.has(room)) {
      io.to(socket.id).emit("room:join:error", { message: "No active meeting found for this room code. Please create a new room or wait for the meeting to start." });
      return;
    }

    socket.join(room);
    emailtoSocketIdMap.set(email, socket.id);
    socketIdToEmailMap.set(socket.id, email);

    if (!roomUsers.has(room)) {
      roomUsers.set(room, new Set());
    }
    roomUsers.get(room).add(socket.id);

    // Notify existing users about the new user (broadcast to room)
    socket.to(room).emit("user:join", { email, id: socket.id });

    // Send existing users to the new user
    const existingUsers = roomUsers.get(room);
    for (const userId of existingUsers) {
      if (userId !== socket.id) {
        const userEmail = socketIdToEmailMap.get(userId);
        io.to(socket.id).emit("user:join", { email: userEmail, id: userId });
      }
    }

    io.to(socket.id).emit("room:join", { email, room });
    console.log(`User ${email} (${socket.id}) joined room ${room}`);
  });

  socket.on("disconnect", async () => {
    console.log(`User with ID: ${socket.id} disconnected`);
    // Remove user from room tracking
    for (const [room, users] of roomUsers.entries()) {
      if (users.has(socket.id)) {
        users.delete(socket.id);
        socket.to(room).emit('user:left', { id: socket.id });
        console.log(`Notified room ${room} that socket ${socket.id} left`);

        if (users.size === 0) {
          // Grace period for page refresh / reconnection before destroying room
          if (roomCleanupTimers.has(room)) {
            clearTimeout(roomCleanupTimers.get(room));
          }
          const timer = setTimeout(async () => {
            roomCleanupTimers.delete(room);
            const currentUsers = roomUsers.get(room);
            if (!currentUsers || currentUsers.size === 0) {
              console.log(`Grace period expired: destroying empty room ${room}`);
              roomUsers.delete(room);
              activeRooms.delete(room);
              try {
                const mockReq = {
                  query: { room },
                  app: app
                };
                const mockRes = {
                  status: (code) => ({
                    json: (data) => {
                      if (code === 200) {
                        console.log(`All files deleted for empty room: ${room}`);
                      } else {
                        console.error(`Failed to delete files for room: ${room}`, data);
                      }
                    }
                  })
                };
                await deleteAllFiles(mockReq, mockRes);
                io.to(room).emit('clear:notes');
              } catch (error) {
                console.error(`Error deleting files for room ${room}:`, error);
              }
            }
          }, 60000); // 60s grace period
          roomCleanupTimers.set(room, timer);
        }
        break;
      }
    }

    const email = socketIdToEmailMap.get(socket.id);
    if (email) {
      emailtoSocketIdMap.delete(email);
      socketIdToEmailMap.delete(socket.id);
    }
  });

  // Legacy one-to-one handlers (kept for compatibility if used elsewhere)
  socket.on("user:call", ({ to, offer }) => {
    io.to(to).emit("incoming:call", { from: socket.id, offer });
  });
  socket.on("call:accepted", ({ to, answer }) => {
    io.to(to).emit("call:accepted", { from: socket.id, answer });
  });
  socket.on('peer:nego:needed', ({ to, offer }) => {
    io.to(to).emit('peer:nego:needed', { from: socket.id, offer });
  });
  socket.on('peer:nego:done', ({ to, answer }) => {
    io.to(to).emit('peer:nego:final', { from: socket.id, answer });
  });

  // Multi-user/room handlers
  socket.on('room:call', ({ room, offer }) => {
    socket.to(room).emit('room:incoming:call', { from: socket.id, offer });
    console.log(`Relayed room:call from ${socket.id} to room ${room}`);
  });

  socket.on('room:call:accepted', ({ room, answer }) => {
    socket.to(room).emit('room:call:accepted', { from: socket.id, answer });
    console.log(`Relayed room:call:accepted from ${socket.id} to room ${room}`);
  });

  socket.on('room:peer:nego:needed', ({ room, offer }) => {
    socket.to(room).emit('room:peer:nego:needed', { from: socket.id, offer });
    console.log(`Relayed room:peer:nego:needed from ${socket.id} to room ${room}`);
  });

  socket.on('room:peer:nego:done', ({ room, answer }) => {
    socket.to(room).emit('room:peer:nego:final', { from: socket.id, answer });
    console.log(`Relayed room:peer:nego:done from ${socket.id} to room ${room}`);
  });

  // <-- FIX: relay ICE candidates for room flow (per-target or broadcast)
  socket.on('room:ice:candidate', ({ room, candidate, to }) => {
    try {
      if (!candidate) return;
      if (to) {
        io.to(to).emit('room:ice:candidate', { candidate, from: socket.id });
        console.log(`Relayed ICE candidate from ${socket.id} -> ${to}`);
      } else if (room) {
        socket.to(room).emit('room:ice:candidate', { candidate, from: socket.id });
        console.log(`Relayed ICE candidate from ${socket.id} -> room ${room}`);
      } else {
        console.warn('room:ice:candidate received without "to" or "room":', socket.id);
      }
    } catch (err) {
      console.error('Error relaying ICE candidate:', err);
    }
  });

  // Chat message forwarding in a room
  socket.on('send:message', ({ room, message }) => {
    const name = socket.user.name;
    socket.to(room).emit('receive:message', { name, message });
  });

  // Handle room leave
  socket.on('room:leave', ({ room }) => {
    console.log(`User ${socket.user.email} (${socket.id}) leaving room ${room}`);
    if (roomUsers.has(room)) {
      roomUsers.get(room).delete(socket.id);
      socket.to(room).emit('user:left', { id: socket.id });
      if (roomUsers.get(room).size === 0) {
        roomUsers.delete(room);
        activeRooms.delete(room);
      }
    }
    socket.leave(room);
  });
});
