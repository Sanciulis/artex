"""Stand-in for a local model server, used by test-module.sh.

Usage: python3 android/test-llm-server.py PORT LOGFILE
Models: good, small (4K context) and chatty (never calls a tool).
Logs one line per chat request: model, key, number of tools and size in bytes.
"""
import http.server
import json
import sys


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, body, status=200, kind='application/json'):
        body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == '/v1/models':
            self.send({'object': 'list', 'data': [{'id': name} for name in ('good', 'small', 'chatty')]})
        elif self.path == '/api/ps':
            self.send({'models': [{'name': 'good', 'context_length': 65536}, {'name': 'small', 'context_length': 4096}]})
        else:
            self.send({'error': 'not found'}, 404)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers['Content-Length']))
        request = json.loads(raw)
        model, tools = request['model'], request.get('tools', [])
        with open(sys.argv[2], 'a') as log:
            print(model, self.headers.get('Authorization'), len(tools), len(raw), file=log)
        if model not in ('good', 'small', 'chatty'):
            return self.send({'error': {'message': f'model "{model}" not found'}}, 404)
        message = {'role': 'assistant', 'content': 'ok'}
        if not request.get('stream'):
            if model != 'chatty' and tools:
                call = {'name': tools[0]['function']['name'], 'arguments': '{"status":"ok"}'}
                message = {'role': 'assistant', 'content': '', 'tool_calls': [{'id': '1', 'type': 'function', 'function': call}]}
            return self.send({'choices': [{'index': 0, 'message': message, 'finish_reason': 'stop'}]})
        chunks = [{'choices': [{'index': 0, 'delta': message, 'finish_reason': None}]},
                  {'choices': [{'index': 0, 'delta': {}, 'finish_reason': 'stop'}]}]
        stream = ''.join(f'data: {json.dumps(chunk)}\n\n' for chunk in chunks) + 'data: [DONE]\n\n'
        self.send(stream.encode(), kind='text/event-stream')


http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), Handler).serve_forever()
