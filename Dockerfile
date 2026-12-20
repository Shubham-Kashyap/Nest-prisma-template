# ------------------------------------------------------------
#     Building Docker Image for Node.js Application
# ------------------------------------------------------------

# Base image
FROM node:20-alpine

# Create app directory
WORKDIR /usr/src/app

# Install app dependencies
COPY package*.json ./
RUN npm ci

# Bundle app source
COPY . .

# Generate Prisma client
RUN npx prisma generate

# Build the application
RUN npm run build

# ------------------------------------------------------------
#     Running Docker Image for Node.js Application
# ------------------------------------------------------------
# Base image
FROM node:20-alpine

# Create app directory
WORKDIR /usr/src/app

COPY package*.json ./
RUN npm ci --only=production
COPY --from=builder /app/dist ./dist

# Expose port
EXPOSE 5000

# Start the application
CMD ["node", "dist/main.js"]
