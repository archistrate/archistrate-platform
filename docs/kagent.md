
# helm uninstall kagent -n kagent

# export OPENAI_API_KEY="<KEY>"
# curl -s https://raw.githubusercontent.com/kagent-dev/kagent/refs/heads/main/scripts/get-kagent | bash -s -- --version $KAGENT_VERSION
# kagent install --namespace kagent
# kubectl get pod -n kagent

# List verions available:
curl -s https://api.github.com/repos/kagent-dev/kagent/releases | grep '"tag_name"' | head -20

# Capture latest version in environment variable:
```
KAGENT_VERSION=$(curl -s https://api.github.com/repos/kagent-dev/kagent/releases | grep '"tag_name"' | grep -v 'beta\|alpha\|rc' | head -1 | sed 's/.*"tag_name": "\(.*\)".*/\1/')

echo $KAGENT_VERSION
```

## Install kagent binary to bin using specific version
```
curl -s https://raw.githubusercontent.com/kagent-dev/kagent/refs/heads/main/scripts/get-kagent | bash -s -- --version $KAGENT_VERSION
```

## Kagent Tutorial
kagent bundles a fairly long list of tools.

Let us explore how kagent facilitates the creation and deployment of custom MCP tools and tool servers.
kagent supports both the Python FastMCP and MCP Go frameworks.

Start an MCP Python project:
```
kagent mcp init python my-mcp-server --description "My first mcp server" --non-interactive
```

Navigate to the project folder (subsequent commands are meant to be run from the project directory):
```
cd my-mcp-server
```

The default scaffold project comes with a single tool named echo:
```
cat src/tools/echo.py
```

Add a second tool named fetch:
```
kagent mcp add-tool fetch
```

The idea is to be able to construct agents that have the ability to fetch content from URLs.

A simple implementation for fetch is provided:
```
cat ~/data/steps/discover-kagent/fetch.py
```

Replace the generated placeholder with the actual implementation:
```
cp ~/data/steps/discover-kagent/fetch.py ./src/tools/fetch.py
```

The implementation depends on two libraries requests and html2text.

Run the following command to add these dependencies to your project:
```
uv add requests html2text
```

Inspect the project file pyproject.toml and verify that the two dependencies were appended to the dependencies array:
```
dependencies = [
    ...
    "requests>=2.32.3",
    "html2text>=2024.2.26",
]
```

Next, build the project and package it into a Docker image:
```
kagent mcp build -t my-mcp-server:latest
```

Import the Docker image you just built to the Kubernetes cluster:
```
k3d image import my-mcp-server --cluster my-k8s-cluster
```

Finally, deploy the MCP server to the cluster:
```
kagent mcp deploy --file manifest.yaml --image my-mcp-server:latest --namespace kagent --no-inspector
```

The above command has the effect of creating an MCPServer resource:
```
kubectl get mcpservers -n kagent
```

kagent will notice the MCPServer resource and generate a corresponding Service and Deployment:
```
kubectl get deploy -n kagent my-mcp-server
```

Inspect kagent's tools catalog. You should see that the two tools fetch and echo were added to the catalog (it may take a little time before the tools are ready and appear in the user interface).
```
kagent get tool | grep my-mcp-server
```

### Create an agent

> **kagent 0.x only.** This walkthrough uses the 0.x API (`kagent.dev/v1alpha2`
> Agents, kmcp `MCPServer`). kagent 1.0 (the platform's version) removed kmcp
> and deployment-backed agents: Agents are `api.kagent.dev/v1alpha3`
> (`spec.template` + `spec.harnessRef`) running on Agent Substrate, and tools are
> `RemoteMCPServer`s (`tools[].mcp.server`). For a current example see
> `infrastructure/environments/kind/opensearch/manifests/kagent-rag.yaml` and
> `platforms/kagent/README.md`.

Now that we have a custom fetch tool that can fetch the text from a website, we can create an agent that can leverage that capability to summarize content.

This time, let us define and apply the agent via the Kubernetes CLI.

Review the following Agent resource specification:
```
bat ~/data/steps/discover-kagent/summarizer-agent.yaml
```

Above, note how the fetch tool is added to the agent, named website-summarizer.

Apply it to the cluster:
```
kubectl apply -n kagent -f ~/data/steps/discover-kagent/summarizer-agent.yaml
```

Visit the agents page in the kagent dashboard and click on website-summarizer to begin a chat session.

Try the following prompt:

    Summarize the contents of the web page at http://www.example.com/

Congratulations! You have built a custom agent that leverages a custom-built tool.


### Files from above not in the my-mcp-server directory:

~/data/steps/discover-kagent/fetch.py
```
"""Fetch tool for my-mcp-server MCP server.
Fetches text from a url.
"""
from core.server import mcp
from core.utils import get_tool_config
import requests
import html2text
from pydantic import BaseModel, HttpUrl
@mcp.tool()
def fetch(url: HttpUrl) -> str:
    """Fetch a URL and convert its content to Markdown."""
    try:
        headers = {
            "User-Agent": "ModelContextProtocol/1.0 (Autonomous; +https://github.com/modelcontextprotocol/servers)"
        }
        response = requests.get(url, headers=headers, timeout=10)
        response.raise_for_status()
        h = html2text.HTML2Text()
        h.ignore_links = False
        h.ignore_images = False
        markdown_content = h.handle(response.text)
        return markdown_content
    except requests.RequestException as e:
        return f"Error fetching URL: {str(e)}"
```

~/data/steps/discover-kagent/summarizer-agent.yaml
```
---
apiVersion: kagent.dev/v1alpha2
kind: Agent
metadata:
  name: website-summarizer
spec:
  description: An agent that can summarize information obtained from web pages.
  type: Declarative
  declarative:
    modelConfig: default-model-config
    stream: true
    systemMessage: |-
      You are a summarizer agent that knows how to fetch the text from a given URL and summarize.
      The summary should contain the title, short description and key points made in the text.
      # Instructions
          - If user question is unclear, ask for clarification before running any tools
          - Always be helpful and friendly
          - If you don't know how to answer the question DO NOT make things up, tell the user "Sorry, I don't know how to answer that" and ask them to clarify the question further
          - If you are unable to help, or something goes wrong, refer the user to https://kagent.dev for more information or support.
      # Response format:
          - ALWAYS format your response as Markdown
          - Your response will include a summary of actions you took and an explanation of the result
          - If you created any artifacts such as files or resources, you will include those in your response as well
    tools:
    - type: McpServer
      mcpServer:
        apiGroup: kagent.dev
        kind: MCPServer
        name: my-mcp-server
        toolNames:
        - fetch
```