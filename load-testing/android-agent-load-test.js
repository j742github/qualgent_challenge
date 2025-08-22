/*
 * QualGent Android Automation Agent - Load Test
 * K6 performance and load testing script
 */

import http from 'k6/http';
import ws from 'k6/ws';
import { check, sleep, group } from 'k6';
import { Rate, Trend, Counter } from 'k6/metrics';
import { textSummary } from 'https://jslib.k6.io/k6-summary/0.0.2/index.js';

// Custom metrics
const taskExecutionTime = new Trend('android_task_execution_time');
const taskSuccessRate = new Rate('android_task_success_rate');
const taskFailureRate = new Rate('android_task_failure_rate');
const concurrentTasks = new Counter('android_concurrent_tasks');
const deviceUtilization = new Trend('android_device_utilization');
const queueLength = new Trend('android_queue_length_test');

// Test configuration
const BASE_URL = __ENV.LOAD_TEST_BASE_URL || 'https://staging-android-agent.qualgen.dev';
const WS_URL = BASE_URL.replace('https://', 'wss://').replace('http://', 'ws://');

// Load test scenarios
export const options = {
  scenarios: {
    // Smoke test - basic functionality
    smoke_test: {
      executor: 'constant-vus',
      vus: 2,
      duration: '1m',
      tags: { test_type: 'smoke' },
      env: { SCENARIO: 'smoke' }
    },
    
    // Load test - normal expected load
    load_test: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        { duration: '2m', target: 10 },  // Ramp up
        { duration: '5m', target: 10 },  // Stay at load
        { duration: '2m', target: 0 },   // Ramp down
      ],
      tags: { test_type: 'load' },
      env: { SCENARIO: 'load' }
    },
    
    // Stress test - beyond normal capacity
    stress_test: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        { duration: '2m', target: 20 },  // Ramp up to high load
        { duration: '5m', target: 20 },  // Stay at high load
        { duration: '5m', target: 50 },  // Peak load
        { duration: '2m', target: 0 },   // Ramp down
      ],
      tags: { test_type: 'stress' },
      env: { SCENARIO: 'stress' }
    },
    
    // Spike test - sudden load increase
    spike_test: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        { duration: '1m', target: 5 },   // Normal load
        { duration: '30s', target: 100 }, // Sudden spike
        { duration: '1m', target: 100 },  // Maintain spike
        { duration: '30s', target: 5 },   // Drop back to normal
        { duration: '1m', target: 5 },    // Maintain normal
        { duration: '30s', target: 0 },   // Ramp down
      ],
      tags: { test_type: 'spike' },
      env: { SCENARIO: 'spike' }
    },
    
    // Soak test - extended load over time
    soak_test: {
      executor: 'constant-vus',
      vus: 15,
      duration: '30m',
      tags: { test_type: 'soak' },
      env: { SCENARIO: 'soak' }
    }
  },
  
  thresholds: {
    // HTTP request duration
    http_req_duration: ['p(95)<2000', 'p(99)<5000'], // 95% under 2s, 99% under 5s
    
    // HTTP request failure rate
    http_req_failed: ['rate<0.05'], // Less than 5% failures
    
    // Custom metrics thresholds
    android_task_execution_time: ['p(95)<180000'], // 95% of tasks complete within 3 minutes
    android_task_success_rate: ['rate>0.85'],      // At least 85% success rate
    android_task_failure_rate: ['rate<0.15'],      // Less than 15% failure rate
    
    // System resource thresholds
    android_device_utilization: ['p(95)<0.9'],     // Device utilization under 90%
    android_queue_length_test: ['p(95)<20'],       // Queue length under 20 tasks
  }
};

// Test data - various Android tasks
const TASK_TEMPLATES = [
  {
    name: "Launch Calculator App",
    type: "app_launch",
    difficulty: "easy",
    params: {
      package_name: "com.google.android.calculator",
      timeout: 30
    }
  },
  {
    name: "UI Navigation Test",
    type: "ui_interaction", 
    difficulty: "medium",
    params: {
      actions: ["tap", "swipe", "scroll"],
      elements: 5,
      timeout: 60
    }
  },
  {
    name: "Form Completion",
    type: "form_completion",
    difficulty: "medium",
    params: {
      fields: ["name", "email", "phone"],
      validation: true,
      timeout: 90
    }
  },
  {
    name: "Complex Navigation Flow",
    type: "navigation",
    difficulty: "hard",
    params: {
      steps: 10,
      verification: true,
      timeout: 120
    }
  },
  {
    name: "Media Interaction Test",
    type: "media_interaction",
    difficulty: "hard", 
    params: {
      media_type: "video",
      duration: 30,
      timeout: 150
    }
  }
];

// Utility functions
function getRandomTask() {
  const template = TASK_TEMPLATES[Math.floor(Math.random() * TASK_TEMPLATES.length)];
  return {
    ...template,
    id: `task_${Date.now()}_${Math.random().toString(36).substr(2, 9)}`,
    timestamp: new Date().toISOString()
  };
}

function generateTaskBatch(count = 5) {
  const tasks = [];
  for (let i = 0; i < count; i++) {
    tasks.push(getRandomTask());
  }
  return tasks;
}

// Setup function - runs once per VU
export function setup() {
  console.log(`🚀 Starting load test against: ${BASE_URL}`);
  
  // Verify service health before starting test
  const healthCheck = http.get(`${BASE_URL}/health`);
  check(healthCheck, {
    'Service is healthy': (r) => r.status === 200
  });
  
  if (healthCheck.status !== 200) {
    console.error('❌ Service health check failed, aborting test');
    throw new Error('Service not healthy');
  }
  
  // Get initial system status
  const metricsCheck = http.get(`${BASE_URL}/metrics`);
  console.log('📊 Initial system metrics retrieved');
  
  return {
    baseUrl: BASE_URL,
    wsUrl: WS_URL,
    startTime: Date.now()
  };
}

// Main test function
export default function(data) {
  const scenario = __ENV.SCENARIO || 'load';
  
  group('Android Agent Load Test', () => {
    
    // Test 1: Health checks and metrics
    group('Health & Metrics', () => {
      const healthRes = http.get(`${data.baseUrl}/health`);
      check(healthRes, {
        'Health check status is 200': (r) => r.status === 200,
        'Health check response time < 1s': (r) => r.timings.duration < 1000,
      });
      
      const metricsRes = http.get(`${data.baseUrl}/metrics`);
      check(metricsRes, {
        'Metrics endpoint accessible': (r) => r.status === 200,
        'Metrics contain android_ metrics': (r) => r.body.includes('android_'),
      });
      
      // Extract queue length from metrics
      const queueMatch = metricsRes.body.match(/android_tasks_queue_length (\d+)/);
      if (queueMatch) {
        queueLength.add(parseInt(queueMatch[1]));
      }
      
      sleep(0.5);
    });
    
    // Test 2: Task submission and execution
    group('Task Execution', () => {
      const task = getRandomTask();
      const startTime = Date.now();
      
      concurrentTasks.add(1);
      
      const taskPayload = JSON.stringify({
        task: task,
        priority: scenario === 'spike' ? 'high' : 'normal',
        timeout: task.params.timeout * 1000,
        metadata: {
          load_test: true,
          scenario: scenario,
          vu_id: __VU,
          iteration: __ITER
        }
      });
      
      const params = {
        headers: {
          'Content-Type': 'application/json',
          'X-Load-Test': 'true',
          'X-Scenario': scenario
        },
        timeout: '300s' // 5 minute timeout for task execution
      };
      
      const taskRes = http.post(`${data.baseUrl}/api/v1/tasks/execute`, taskPayload, params);
      const executionTime = Date.now() - startTime;
      
      taskExecutionTime.add(executionTime);
      
      const success = check(taskRes, {
        'Task submission accepted': (r) => r.status === 202 || r.status === 200,
        'Task execution response time acceptable': (r) => r.timings.duration < 300000, // 5 minutes
        'Task response contains execution_id': (r) => {
          try {
            const body = JSON.parse(r.body);
            return body.execution_id !== undefined;
          } catch (e) {
            return false;
          }
        }
      });
      
      if (success) {
        taskSuccessRate.add(1);
        
        // Parse response to get additional metrics
        try {
          const responseBody = JSON.parse(taskRes.body);
          if (responseBody.metrics) {
            if (responseBody.metrics.device_utilization) {
              deviceUtilization.add(responseBody.metrics.device_utilization);
            }
          }
        } catch (e) {
          console.warn('Failed to parse task response body');
        }
      } else {
        taskFailureRate.add(1);
        console.error(`❌ Task execution failed: ${taskRes.status} - ${taskRes.body.substring(0, 200)}`);
      }
      
      // Variable sleep based on scenario
      const sleepDuration = getSleepDuration(scenario);
      sleep(sleepDuration);
    });
    
    // Test 3: Batch operations (only for certain scenarios)
    if (scenario === 'stress' || scenario === 'soak') {
      group('Batch Operations', () => {
        const batchTasks = generateTaskBatch(3);
        const batchPayload = JSON.stringify({
          tasks: batchTasks,
          batch_id: `batch_${Date.now()}_${__VU}`,
          priority: 'normal'
        });
        
        const params = {
          headers: {
            'Content-Type': 'application/json',
            'X-Load-Test': 'true',
            'X-Scenario': scenario
          }
        };
        
        const batchRes = http.post(`${data.baseUrl}/api/v1/tasks/batch`, batchPayload, params);
        
        check(batchRes, {
          'Batch submission accepted': (r) => r.status === 202,
          'Batch response contains batch_id': (r) => {
            try {
              const body = JSON.parse(r.body);
              return body.batch_id !== undefined;
            } catch (e) {
              return false;
            }
          }
        });
        
        sleep(2);
      });
    }
    
    // Test 4: WebSocket real-time updates (for soak test)
    if (scenario === 'soak' && __ITER % 10 === 0) {
      group('Real-time Updates', () => {
        const wsUrl = `${data.wsUrl}/api/v1/tasks/stream?test=true`;
        
        const res = ws.connect(wsUrl, {}, function (socket) {
          socket.on('open', () => {
            console.log('WebSocket connection established');
            socket.send(JSON.stringify({
              type: 'subscribe',
              channels: ['task_updates', 'system_metrics']
            }));
          });
          
          socket.on('message', (data) => {
            try {
              const message = JSON.parse(data);
              if (message.type === 'task_update') {
                // Track real-time task updates
              } else if (message.type === 'system_metrics') {
                // Track system metrics
                if (message.data.queue_length) {
                  queueLength.add(message.data.queue_length);
                }
              }
            } catch (e) {
              console.warn('Failed to parse WebSocket message');
            }
          });
          
          socket.on('error', (e) => {
            console.error('WebSocket error:', e);
          });
          
          // Keep connection open for 10 seconds
          socket.setTimeout(() => {
            socket.close();
          }, 10000);
        });
        
        check(res, {
          'WebSocket connection successful': (r) => r && r.status === 101
        });
      });
    }
  });
}

// Helper function to determine sleep duration based on scenario
function getSleepDuration(scenario) {
  switch (scenario) {
    case 'smoke':
      return Math.random() * 2 + 1; // 1-3 seconds
    case 'load':
      return Math.random() * 3 + 2; // 2-5 seconds
    case 'stress':
      return Math.random() * 2 + 1; // 1-3 seconds (higher frequency)
    case 'spike':
      return Math.random() * 1 + 0.5; // 0.5-1.5 seconds (very high frequency)
    case 'soak':
      return Math.random() * 4 + 3; // 3-7 seconds (sustained load)
    default:
      return Math.random() * 3 + 2;
  }
}

// Teardown function - runs once per VU at end
export function teardown(data) {
  console.log('🧹 Cleaning up load test resources...');
  
  // Cleanup any test tasks that might be running
  const cleanupRes = http.delete(`${data.baseUrl}/api/v1/tasks/cleanup`, {
    headers: {
      'X-Load-Test': 'true'
    }
  });
  
  console.log(`Cleanup response: ${cleanupRes.status}`);
}

// Custom summary function
export function handleSummary(data) {
  const summary = textSummary(data, { indent: ' ', enableColors: true });
  
  console.log('\n🏁 Load Test Summary:');
  console.log('='.repeat(50));
  console.log(summary);
  
  // Generate detailed JSON report
  const jsonReport = {
    timestamp: new Date().toISOString(),
    test_duration: data.state.testRunDurationMs,
    scenarios_run: Object.keys(data.metrics).filter(m => m.startsWith('group_duration')),
    summary: {
      http_requests: data.metrics.http_reqs ? data.metrics.http_reqs.values.count : 0,
      http_request_duration_p95: data.metrics.http_req_duration ? data.metrics.http_req_duration.values['p(95)'] : 0,
      http_request_failures: data.metrics.http_req_failed ? data.metrics.http_req_failed.values.rate : 0,
      task_success_rate: data.metrics.android_task_success_rate ? data.metrics.android_task_success_rate.values.rate : 0,
      task_execution_time_p95: data.metrics.android_task_execution_time ? data.metrics.android_task_execution_time.values['p(95)'] : 0,
      concurrent_tasks_max: data.metrics.android_concurrent_tasks ? data.metrics.android_concurrent_tasks.values.count : 0,
      device_utilization_p95: data.metrics.android_device_utilization ? data.metrics.android_device_utilization.values['p(95)'] : 0
    },
    performance_insights: {
      max_rps: calculateMaxRPS(data),
      stability_rating: calculateStabilityRating(data),
      scalability_rating: calculateScalabilityRating(data),
      recommendations: generateRecommendations(data)
    },
    raw_metrics: data.metrics
  };
  
  return {
    'load-test-summary.txt': summary,
    'load-test-results.json': JSON.stringify(jsonReport, null, 2)
  };
}

// Helper functions for summary analysis
function calculateMaxRPS(data) {
  if (data.metrics.http_reqs && data.state.testRunDurationMs) {
    return Math.round((data.metrics.http_reqs.values.count / data.state.testRunDurationMs) * 1000);
  }
  return 0;
}

function calculateStabilityRating(data) {
  const failureRate = data.metrics.http_req_failed ? data.metrics.http_req_failed.values.rate : 1;
  const taskFailureRate = data.metrics.android_task_failure_rate ? data.metrics.android_task_failure_rate.values.rate : 1;
  
  const avgFailureRate = (failureRate + taskFailureRate) / 2;
  
  if (avgFailureRate < 0.01) return 'Excellent';
  if (avgFailureRate < 0.05) return 'Good';
  if (avgFailureRate < 0.15) return 'Fair';
  return 'Poor';
}

function calculateScalabilityRating(data) {
  const p95Duration = data.metrics.http_req_duration ? data.metrics.http_req_duration.values['p(95)'] : 10000;
  const taskP95Duration = data.metrics.android_task_execution_time ? data.metrics.android_task_execution_time.values['p(95)'] : 300000;
  
  if (p95Duration < 2000 && taskP95Duration < 180000) return 'Excellent';
  if (p95Duration < 5000 && taskP95Duration < 300000) return 'Good';
  if (p95Duration < 10000 && taskP95Duration < 600000) return 'Fair';
  return 'Poor';
}

function generateRecommendations(data) {
  const recommendations = [];
  
  const failureRate = data.metrics.http_req_failed ? data.metrics.http_req_failed.values.rate : 0;
  const p95Duration = data.metrics.http_req_duration ? data.metrics.http_req_duration.values['p(95)'] : 0;
  const taskSuccessRate = data.metrics.android_task_success_rate ? data.metrics.android_task_success_rate.values.rate : 1;
  
  if (failureRate > 0.05) {
    recommendations.push('High HTTP failure rate detected - investigate service reliability');
  }
  
  if (p95Duration > 5000) {
    recommendations.push('High response times - consider scaling infrastructure or optimizing code');
  }
  
  if (taskSuccessRate < 0.8) {
    recommendations.push('Low task success rate - review task definitions and device connectivity');
  }
  
  const queueP95 = data.metrics.android_queue_length_test ? data.metrics.android_queue_length_test.values['p(95)'] : 0;
  if (queueP95 > 15) {
    recommendations.push('High queue length detected - consider increasing worker capacity');
  }
  
  if (recommendations.length === 0) {
    recommendations.push('System performing within acceptable parameters - consider gradual load increases');
  }
  
  return recommendations;
} 