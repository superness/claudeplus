#!/bin/bash

# Start Browser Studio for Claude Plus

echo "🌐 Starting Browser Studio..."
echo ""

# Check if proxy is running
if ! nc -z localhost 8081 2>/dev/null; then
    echo "⚠️  Proxy server is not running on port 8081"
    echo "Starting proxy server first..."
    cd proxy && npm install && node server.js &
    PROXY_PID=$!
    echo "Proxy started with PID: $PROXY_PID"
    cd ..
    sleep 2
fi

# Start simple HTTP server for the browser studio interface
echo "Starting web server for Browser Studio interface..."
python3 -m http.server 3011 &
HTTP_PID=$!

echo ""
echo "✅ Browser Studio is ready!"
echo ""
echo "🌐 Open in browser: http://localhost:3011/browser-studio.html"
echo ""
echo "Features:"
echo "  • Launch and manage browser sessions (Chromium/Firefox/WebKit)"
echo "  • Navigate, click, type, evaluate JavaScript"
echo "  • Live screenshots with auto-refresh"
echo "  • Console log viewer with filtering"
echo "  • Get text content and element attributes"
echo ""
echo "Press Ctrl+C to stop..."
echo ""

# Wait for interrupt
trap "kill $HTTP_PID 2>/dev/null; exit" INT TERM
wait
