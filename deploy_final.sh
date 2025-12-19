cat > deploy_final.sh << 'EOFDEPLOY'
#!/bin/bash
set -e

echo "========================================"
echo "  Déploiement Final - Production Ready"
echo "  Workaround Edge Services (Polling)"
echo "========================================"
echo ""

# ============================================
# 1. Installation OpenResty + AWS CLI v2
# ============================================
echo "[1/5] Installation des packages..."

apt-get update -qq
apt-get install -y wget gnupg ca-certificates lsb-release unzip

wget -qO - https://openresty.org/package/pubkey.gpg | apt-key add -
echo "deb http://openresty.org/package/ubuntu $(lsb_release -sc) main" \
    > /etc/apt/sources.list.d/openresty.list
apt-get update -qq
apt-get install -y openresty

ln -sf /usr/local/openresty/nginx/sbin/nginx /usr/sbin/nginx

cd /tmp
curl -sS "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip"
unzip -q awscliv2.zip
./aws/install
rm -rf aws awscliv2.zip

echo "✅ Packages installés"

# ============================================
# 2. Configuration AWS
# ============================================
echo "[2/5] Configuration AWS..."

mkdir -p ~/.aws
mkdir -p /etc/nginx/aws

cat > ~/.aws/config << 'EOF'
[default]
region = fr-par
output = json
services = scw-fr-par

[services scw-fr-par]
s3 =
  endpoint_url = https://s3.fr-par.scw.cloud
  signature_version = s3v4
  max_concurrent_requests = 100
  max_queue_size = 1000
s3api =
  endpoint_url = https://s3.fr-par.scw.cloud
EOF

cat > ~/.aws/credentials << 'EOF'
[default]
aws_access_key_id = SCWxxxxxxxxxxxxxxx
aws_secret_access_key = c2a2a5dd-xxxx-xxxx-xxxx-xxxxxxxxxxx
EOF

chmod 600 ~/.aws/credentials ~/.aws/config
cp ~/.aws/credentials /etc/nginx/aws/credentials
chmod 644 /etc/nginx/aws/credentials

echo "✅ AWS CLI configuré"
echo "⚠️  IMPORTANT: Modifiez /etc/nginx/aws/credentials avec vos vraies clés"

# ============================================
# 3. Configuration Nginx + Lua
# ============================================
echo "[3/5] Configuration Nginx..."

mkdir -p /var/log/nginx
mkdir -p /tmp/chunks
mkdir -p /tmp/uploads

cat > /usr/local/openresty/nginx/conf/nginx.conf << 'EOFNGINX'
worker_processes auto;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log;

events {
    worker_connections 768;
}

http {
    sendfile on;
    include mime.types;
    default_type application/octet-stream;
    access_log /var/log/nginx/access.log;
    
    server {
        listen 80 default_server;
        server_name _;
        
        client_max_body_size 5M;
        client_body_timeout 60s;
        
        root /usr/local/openresty/nginx/html;
        index index.html;
        
        add_header Access-Control-Allow-Origin * always;
        add_header Access-Control-Allow-Methods "GET, POST, OPTIONS" always;
        add_header Access-Control-Allow-Headers "X-Upload-ID, X-Chunk-Index, Content-Type" always;
        
        if ($request_method = 'OPTIONS') {
            return 204;
        }
        
        location = / {
            try_files /index.html =404;
        }
        
        location = /upload-chunk {
            client_body_in_file_only clean;
            client_body_temp_path /tmp/chunks;
            
            content_by_lua_block {
                local cjson = require "cjson"
                ngx.req.read_body()
                local chunk = ngx.req.get_body_file()
                
                if not chunk then
                    ngx.status = 400
                    ngx.say(cjson.encode({error = "No chunk"}))
                    return
                end
                
                local id = ngx.var.http_x_upload_id
                local idx = ngx.var.http_x_chunk_index
                
                if not id then
                    ngx.status = 400
                    ngx.say(cjson.encode({error = "Missing upload_id"}))
                    return
                end
                
                os.execute("mkdir -p /tmp/uploads/" .. id)
                os.execute(string.format('cp "%s" "/tmp/uploads/%s/chunk_%06d"', chunk, id, tonumber(idx)))
                
                ngx.header["Content-Type"] = "application/json"
                ngx.say(cjson.encode({ok = true}))
            }
        }
        
        location = /upload-finalize {
            content_by_lua_block {
                local cjson = require "cjson"
                ngx.req.read_body()
                local body = ngx.req.get_body_data()
                
                if not body then
                    ngx.status = 400
                    ngx.say(cjson.encode({error = "No body"}))
                    return
                end
                
                local ok, data = pcall(cjson.decode, body)
                if not ok then
                    ngx.status = 400
                    ngx.say(cjson.encode({error = "Invalid JSON"}))
                    return
                end
                
                local id = data.id
                local name = data.name
                local chunks = data.chunks
                local bucket = data.bucket
                
                local creds = io.open("/etc/nginx/aws/credentials", "r")
                if not creds then
                    ngx.status = 500
                    ngx.say(cjson.encode({error = "Cannot read credentials"}))
                    return
                end
                
                local key, secret = "", ""
                for line in creds:lines() do
                    key = line:match("aws_access_key_id%s*=%s*(.+)") or key
                    secret = line:match("aws_secret_access_key%s*=%s*(.+)") or secret
                end
                creds:close()
                
                key = key:gsub("^%s*(.-)%s*$", "%1")
                secret = secret:gsub("^%s*(.-)%s*$", "%1")
                
                if key == "" or secret == "" then
                    ngx.status = 500
                    ngx.say(cjson.encode({error = "Empty credentials"}))
                    return
                end
                
                local script = io.open("/tmp/script_" .. id .. ".sh", "w")
                if not script then
                    ngx.status = 500
                    ngx.say(cjson.encode({error = "Cannot create script"}))
                    return
                end
                
                -- Nettoyer le nom de fichier (caractères alphanumériques + . - _ uniquement)
                local safe_name = name:gsub('[^%w%.%-_]', '_')
                
                script:write(string.format([[#!/bin/bash
LOG="/tmp/upload_%s.log"
exec > "$LOG" 2>&1
set -x

echo '{"status":"assembling","progress":20}' > /tmp/status_%s.json

cat /tmp/uploads/%s/chunk_* > /tmp/file_%s.dat 2>&1
FILE_SIZE=$(stat -c%%s /tmp/file_%s.dat 2>/dev/null || echo 0)

if [ "$FILE_SIZE" -eq 0 ]; then
  echo '{"status":"error","progress":0,"message":"Empty file"}' > /tmp/status_%s.json
  exit 1
fi

echo '{"status":"uploading","progress":60}' > /tmp/status_%s.json

export AWS_ACCESS_KEY_ID='%s'
export AWS_SECRET_ACCESS_KEY='%s'

S3_KEY="uploads/%s"
aws s3 cp /tmp/file_%s.dat "s3://%s/$S3_KEY" --endpoint-url https://s3.fr-par.scw.cloud 2>&1

if [ $? -eq 0 ]; then
  URL="https://%s.s3.fr-par.scw.cloud/$S3_KEY"
  SIZE_MB=$(awk "BEGIN {printf \"%%0.2f\", $FILE_SIZE/1048576}")
  echo "{\"status\":\"success\",\"progress\":100,\"url\":\"$URL\",\"size_mb\":\"$SIZE_MB\"}" > /tmp/status_%s.json
else
  echo '{"status":"error","progress\":0,"message":"S3 upload failed"}' > /tmp/status_%s.json
fi

rm -rf /tmp/uploads/%s /tmp/file_%s.dat /tmp/script_%s.sh
]], id, id, id, id, id, id, id, key, secret, safe_name, id, bucket, bucket, id, id, id, id, id))
                
                script:close()
                os.execute("chmod +x /tmp/script_" .. id .. ".sh")
                os.execute("nohup bash /tmp/script_" .. id .. ".sh >/dev/null 2>&1 &")
                
                ngx.header["Content-Type"] = "application/json"
                ngx.say(cjson.encode({ok = true, id = id}))
            }
        }
        
        location = /status {
            content_by_lua_block {
                local cjson = require "cjson"
                local id = ngx.var.arg_id
                local f = io.open("/tmp/status_" .. id .. ".json", "r")
                
                if f then
                    local content = f:read("*all")
                    f:close()
                    ngx.header["Content-Type"] = "application/json"
                    ngx.say(content)
                else
                    ngx.header["Content-Type"] = "application/json"
                    ngx.say('{"status":"processing","progress":10}')
                end
            }
        }
    }
}
EOFNGINX

echo "✅ Nginx configuré"

# ============================================
# 4. Interface Web
# ============================================
echo "[4/5] Création interface web..."

rm -f /usr/local/openresty/nginx/html/index.html

cat > /usr/local/openresty/nginx/html/index.html << 'EOFHTML'
<!DOCTYPE html>
<html>
<head>
    <meta charset="UTF-8">
    <title>Upload Chunked - Edge Services Workaround</title>
    <style>
        body { font-family: system-ui, sans-serif; max-width: 700px; margin: 50px auto; padding: 20px; background: #f5f5f5; }
        .container { background: white; padding: 30px; border-radius: 8px; box-shadow: 0 2px 8px rgba(0,0,0,0.1); }
        h1 { color: #333; margin-top: 0; }
        input, button { font-size: 16px; padding: 12px; margin: 10px 0; width: 100%; box-sizing: border-box; }
        button { background: linear-gradient(135deg, #667eea 0%, #764ba2 100%); color: white; border: none; border-radius: 6px; cursor: pointer; font-weight: 600; }
        button:hover { opacity: 0.9; }
        button:disabled { opacity: 0.6; cursor: not-allowed; }
        #progress { width: 100%; height: 40px; background: #e0e0e0; margin: 20px 0; border-radius: 20px; overflow: hidden; }
        #bar { height: 100%; background: linear-gradient(90deg, #667eea 0%, #764ba2 100%); width: 0%; transition: width 0.3s; display: flex; align-items: center; justify-content: center; color: white; font-weight: bold; }
        #log { background: #f9f9f9; padding: 15px; max-height: 350px; overflow-y: auto; font-family: monospace; font-size: 13px; border-radius: 6px; border: 1px solid #ddd; line-height: 1.6; }
        .info { background: #e3f2fd; padding: 15px; border-radius: 6px; margin: 20px 0; border-left: 4px solid #2196F3; }
        .timer { color: #666; font-size: 14px; margin-top: 10px; }
    </style>
</head>
<body>
    <div class="container">
        <h1>Workaround Chunk Edge Service</h1>
        <p style="color: #666;">Test Edge Services</p>
        
        <div class="info">
            <strong> Workaround </strong><br>
            • Chunks 2MB uploadés séquentiellement<br>
            • Background processing + polling 2s<br>
            • Compatible Edge Services + HTTPS<br>
            • Retry automatique 3×
        </div>
        
        <input type="file" id="file">
        <input type="text" id="bucket" placeholder="Bucket S3" value="riseup-scw-test">
        <button onclick="upload()" id="uploadBtn"> Upload</button>
        
        <div id="progress"><div id="bar">0%</div></div>
        <div class="timer" id="timer"></div>
        <div id="log"></div>
    </div>
    
    <script>
    const CHUNK_SIZE = 2 * 1024 * 1024;
    const MAX_POLL_TIME = 15 * 60 * 1000;
    const POLL_INTERVAL = 2000;
    const MAX_RETRIES = 3;
    
    function log(msg) {
        document.getElementById('log').innerHTML += msg + '<br>';
        document.getElementById('log').scrollTop = document.getElementById('log').scrollHeight;
    }
    
    function formatTime(s) {
        const m = Math.floor(s / 60);
        const sec = s % 60;
        return m > 0 ? m + 'm ' + sec + 's' : sec + 's';
    }
    
    async function uploadChunkWithRetry(chunk, id, index, attempt = 1) {
        try {
            const form = new FormData();
            form.append('chunk', chunk);
            
            const controller = new AbortController();
            const timeout = setTimeout(() => controller.abort(), 60000);
            
            const res = await fetch('/upload-chunk', {
                method: 'POST',
                headers: {
                    'X-Upload-ID': id,
                    'X-Chunk-Index': index
                },
                body: form,
                signal: controller.signal
            });
            
            clearTimeout(timeout);
            
            if (!res.ok) throw new Error('HTTP ' + res.status);
            return true;
            
        } catch (error) {
            if (attempt < MAX_RETRIES) {
                log('⚠️ Chunk ' + (index + 1) + ' retry ' + attempt + '...');
                await new Promise(r => setTimeout(r, 2000));
                return uploadChunkWithRetry(chunk, id, index, attempt + 1);
            } else {
                throw new Error('Chunk ' + (index + 1) + ' failed: ' + error.message);
            }
        }
    }
    
    async function upload() {
        const file = document.getElementById('file').files[0];
        const bucket = document.getElementById('bucket').value;
        const uploadBtn = document.getElementById('uploadBtn');
        
        if (!file || !bucket) {
            alert('Sélectionnez un fichier et un bucket');
            return;
        }
        
        uploadBtn.disabled = true;
        uploadBtn.textContent = 'Upload en cours...';
        
        const id = Date.now();
        const chunks = Math.ceil(file.size / CHUNK_SIZE);
        
        document.getElementById('log').innerHTML = '';
        document.getElementById('timer').innerHTML = '';
        
        log('📁 ' + file.name + ' (' + (file.size/1024/1024).toFixed(2) + ' MB)');
        log('📦 ' + chunks + ' chunks de 2MB');
        log('');
        
        const startTime = Date.now();
        const timerInterval = setInterval(function() {
            const elapsed = Math.floor((Date.now() - startTime) / 1000);
            document.getElementById('timer').textContent = '⏱️ ' + formatTime(elapsed);
        }, 1000);
        
        try {
            for (let i = 0; i < chunks; i++) {
                const chunk = file.slice(i * CHUNK_SIZE, (i + 1) * CHUNK_SIZE);
                await uploadChunkWithRetry(chunk, id, i);
                
                const pct = Math.round(((i + 1) / chunks) * 50);
                document.getElementById('bar').style.width = pct + '%';
                document.getElementById('bar').textContent = pct + '%';
                
                if (i % 20 === 0 || i === chunks - 1) {
                    log('✓ Chunk ' + (i + 1) + '/' + chunks);
                }
            }
            
            log('');
            log('🔧 Assemblage + S3...');
            
            const finalRes = await fetch('/upload-finalize', {
                method: 'POST',
                headers: {'Content-Type': 'application/json'},
                body: JSON.stringify({
                    id: id,
                    name: file.name,
                    chunks: chunks,
                    bucket: bucket
                })
            });
            
            if (!finalRes.ok) throw new Error('Finalize failed');
            
            const pollStartTime = Date.now();
            let lastStatus = '';
            
            while (Date.now() - pollStartTime < MAX_POLL_TIME) {
                await new Promise(r => setTimeout(r, POLL_INTERVAL));
                
                try {
                    const statusRes = await fetch('/status?id=' + id);
                    const data = await statusRes.json();
                    
                    const pct = 50 + Math.round(data.progress * 0.5);
                    document.getElementById('bar').style.width = pct + '%';
                    document.getElementById('bar').textContent = pct + '%';
                    
                    if (data.status === 'success') {
                        clearInterval(timerInterval);
                        const duration = Math.floor((Date.now() - startTime) / 1000);
                        log('');
                        log('✅ SUCCÈS !');
                        log('⏱️ Durée: ' + formatTime(duration));
                        log('📦 Taille: ' + (data.size_mb || '?') + ' MB');
                        log('🔗 ' + data.url);
                        uploadBtn.textContent = '✅ Terminé';
                        uploadBtn.disabled = false;
                        break;
                        
                    } else if (data.status === 'error') {
                        clearInterval(timerInterval);
                        log('');
                        log('❌ ERREUR: ' + (data.message || 'Upload failed'));
                        uploadBtn.textContent = 'Réessayer';
                        uploadBtn.disabled = false;
                        break;
                        
                    } else {
                        const statusMsg = data.status + '... ' + data.progress + '%';
                        if (statusMsg !== lastStatus) {
                            log('⏳ ' + statusMsg);
                            lastStatus = statusMsg;
                        }
                    }
                } catch (e) {
                    // Continue polling même en cas d'erreur temporaire
                }
            }
            
            if (Date.now() - pollStartTime >= MAX_POLL_TIME) {
                clearInterval(timerInterval);
                log('⚠️ Timeout 15min - vérifiez S3 manuellement');
                uploadBtn.textContent = 'Réessayer';
                uploadBtn.disabled = false;
            }
            
        } catch (error) {
            clearInterval(timerInterval);
            log('❌ ERREUR: ' + error.message);
            uploadBtn.textContent = 'Réessayer';
            uploadBtn.disabled = false;
        }
    }
    </script>
</body>
</html>
EOFHTML

chmod 644 /usr/local/openresty/nginx/html/index.html

echo "✅ Interface web créée"

# ============================================
# 5. Service systemd
# ============================================
echo "[5/5] Configuration service..."

cat > /etc/systemd/system/openresty.service << 'EOFSERVICE'
[Unit]
Description=OpenResty
After=network.target

[Service]
Type=forking
PIDFile=/run/nginx.pid
ExecStartPre=/usr/local/openresty/nginx/sbin/nginx -t
ExecStart=/usr/local/openresty/nginx/sbin/nginx
ExecReload=/bin/kill -s HUP $MAINPID
ExecStop=/bin/kill -s QUIT $MAINPID
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOFSERVICE

systemctl daemon-reload
systemctl enable openresty
systemctl stop openresty 2>/dev/null || true
systemctl start openresty

echo "✅ Service démarré"

# ============================================
# Résumé
# ============================================
echo ""
echo "========================================"
echo "  ✅ Déploiement FINAL terminé !"
echo "========================================"
echo ""
echo "🌐 Interface: http://$(curl -s ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')"
echo ""
echo ""
echo "⚠️  Configuration requise:"
echo "   vim /etc/nginx/aws/credentials"
echo "   Créer Edge Services Pipeline > rattachement LB > Backend IP Instance"
echo ""

EOFDEPLOY

chmod +x deploy_final.sh
