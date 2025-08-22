#!/usr/bin/env python3
"""
QualGent Android Automation Agent - Main Entry Point
Integrates with Google's agent-starter-pack and AndroidWorld for intelligent task execution
"""

import asyncio
import json
import logging
import os
import sys
import time
from pathlib import Path
from typing import Dict, Any, List, Optional
import argparse
from dataclasses import dataclass, asdict

# Third-party imports
import openai
from google.cloud import aiplatform
from opentelemetry import trace, metrics
from opentelemetry.exporter.jaeger.thrift import JaegerExporter
from opentelemetry.instrumentation.requests import RequestsInstrumentor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.metrics.export import PeriodicExportingMetricReader
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor

# Local imports
from .agent_integration import QualGenAgent
from .android_world_runner import AndroidWorldRunner
from .observability import setup_observability, get_logger, MetricsCollector
from .task_generator import AndroidTaskGenerator
from .device_manager import DeviceManager
from .config import AgentConfig

@dataclass
class ExecutionSummary:
    """Summary of agent execution results"""
    total_episodes: int
    successful_episodes: int
    failed_episodes: int
    success_rate: float
    average_duration: float
    total_duration: float
    errors: List[str]
    metrics: Dict[str, Any]

class QualGenAndroidAgent:
    """Main Android automation agent orchestrator"""
    
    def __init__(self, config: AgentConfig):
        self.config = config
        self.logger = get_logger(__name__)
        self.tracer = trace.get_tracer(__name__)
        self.metrics = MetricsCollector()
        
        # Core components
        self.device_manager = DeviceManager(config.device_config)
        self.task_generator = AndroidTaskGenerator(config.agent_config)
        self.agent = QualGenAgent(config.agent_config)
        self.runner = AndroidWorldRunner(
            agent=self.agent,
            device_manager=self.device_manager,
            config=config.android_world_config
        )
        
        # Execution state
        self.execution_summary = ExecutionSummary(
            total_episodes=0,
            successful_episodes=0, 
            failed_episodes=0,
            success_rate=0.0,
            average_duration=0.0,
            total_duration=0.0,
            errors=[],
            metrics={}
        )

    async def initialize(self) -> bool:
        """Initialize all components and validate setup"""
        with self.tracer.start_as_current_span("agent_initialization") as span:
            try:
                self.logger.info("Initializing QualGent Android Agent...")
                
                # Initialize device connections
                await self.device_manager.initialize()
                connected_devices = await self.device_manager.get_connected_devices()
                
                if not connected_devices:
                    raise RuntimeError("No Android devices connected")
                
                self.logger.info(f"Connected to {len(connected_devices)} devices: {connected_devices}")
                span.set_attribute("connected_devices", len(connected_devices))
                
                # Initialize AI agent
                await self.agent.initialize()
                
                # Validate AndroidWorld setup
                if not await self.runner.validate_setup():
                    raise RuntimeError("AndroidWorld setup validation failed")
                
                self.logger.info("Agent initialization completed successfully")
                return True
                
            except Exception as e:
                self.logger.error(f"Agent initialization failed: {e}")
                span.record_exception(e)
                span.set_status(trace.Status(trace.StatusCode.ERROR, str(e)))
                return False

    async def generate_task_episode(self, episode_id: int) -> Optional[Dict[str, Any]]:
        """Generate a task episode using AI"""
        with self.tracer.start_as_current_span("task_generation") as span:
            try:
                span.set_attribute("episode_id", episode_id)
                
                # Generate task using AI
                task = await self.task_generator.generate_task(
                    difficulty_level=self._get_dynamic_difficulty(episode_id),
                    task_type=self._select_task_type(episode_id)
                )
                
                if not task:
                    self.logger.warning(f"Failed to generate task for episode {episode_id}")
                    return None
                
                self.logger.info(f"Generated task for episode {episode_id}: {task['name']}")
                span.set_attribute("task_name", task['name'])
                span.set_attribute("task_type", task['type'])
                
                return task
                
            except Exception as e:
                self.logger.error(f"Task generation failed for episode {episode_id}: {e}")
                span.record_exception(e)
                return None

    async def execute_episode(self, episode_id: int, task: Dict[str, Any]) -> Dict[str, Any]:
        """Execute a single task episode"""
        with self.tracer.start_as_current_span("episode_execution") as span:
            start_time = time.time()
            episode_result = {
                'episode_id': episode_id,
                'task': task,
                'success': False,
                'duration': 0,
                'error': None,
                'metrics': {},
                'artifacts': []
            }
            
            try:
                span.set_attribute("episode_id", episode_id)
                span.set_attribute("task_name", task['name'])
                
                self.logger.info(f"Executing episode {episode_id}: {task['name']}")
                
                # Record metrics
                self.metrics.increment_counter('episodes_started_total')
                
                # Execute task using AndroidWorld runner
                result = await self.runner.execute_task(task)
                
                episode_result.update({
                    'success': result.get('success', False),
                    'metrics': result.get('metrics', {}),
                    'artifacts': result.get('artifacts', [])
                })
                
                if episode_result['success']:
                    self.metrics.increment_counter('episodes_completed_total')
                    self.logger.info(f"Episode {episode_id} completed successfully")
                else:
                    self.metrics.increment_counter('episodes_failed_total')
                    self.logger.warning(f"Episode {episode_id} failed: {result.get('error', 'Unknown error')}")
                    episode_result['error'] = result.get('error')
                
            except Exception as e:
                self.logger.error(f"Episode {episode_id} execution error: {e}")
                episode_result['error'] = str(e)
                span.record_exception(e)
                self.metrics.increment_counter('episodes_failed_total')
            
            finally:
                duration = time.time() - start_time
                episode_result['duration'] = duration
                span.set_attribute("duration", duration)
                span.set_attribute("success", episode_result['success'])
                
                # Record duration metric
                self.metrics.record_histogram('episode_duration_seconds', duration)
                
            return episode_result

    async def run_episodes(self, num_episodes: int) -> ExecutionSummary:
        """Run multiple task episodes"""
        with self.tracer.start_as_current_span("agent_execution") as span:
            start_time = time.time()
            results = []
            
            try:
                span.set_attribute("total_episodes", num_episodes)
                self.logger.info(f"Starting execution of {num_episodes} episodes")
                
                for episode_id in range(1, num_episodes + 1):
                    try:
                        # Generate task
                        task = await self.generate_task_episode(episode_id)
                        if not task:
                            self.execution_summary.errors.append(f"Episode {episode_id}: Task generation failed")
                            continue
                        
                        # Execute episode
                        result = await self.execute_episode(episode_id, task)
                        results.append(result)
                        
                        # Update running summary
                        self._update_execution_summary(result)
                        
                        # Save intermediate results
                        await self._save_intermediate_results(results)
                        
                        # Adaptive delay based on success rate
                        if episode_id % 5 == 0:
                            delay = self._calculate_adaptive_delay()
                            if delay > 0:
                                self.logger.info(f"Adaptive delay: {delay}s")
                                await asyncio.sleep(delay)
                    
                    except Exception as e:
                        self.logger.error(f"Episode {episode_id} failed with error: {e}")
                        self.execution_summary.errors.append(f"Episode {episode_id}: {str(e)}")
                        continue
                
                # Finalize summary
                total_duration = time.time() - start_time
                self.execution_summary.total_duration = total_duration
                
                if results:
                    successful = sum(1 for r in results if r['success'])
                    self.execution_summary.successful_episodes = successful
                    self.execution_summary.failed_episodes = len(results) - successful
                    self.execution_summary.success_rate = successful / len(results)
                    self.execution_summary.average_duration = sum(r['duration'] for r in results) / len(results)
                
                # Save final results
                await self._save_final_results(results)
                
                span.set_attribute("successful_episodes", self.execution_summary.successful_episodes)
                span.set_attribute("failed_episodes", self.execution_summary.failed_episodes)
                span.set_attribute("success_rate", self.execution_summary.success_rate)
                
                self.logger.info(f"Execution completed: {self.execution_summary.successful_episodes}/{len(results)} successful")
                
            except Exception as e:
                self.logger.error(f"Agent execution failed: {e}")
                span.record_exception(e)
                self.execution_summary.errors.append(f"Global error: {str(e)}")
            
            return self.execution_summary

    def _get_dynamic_difficulty(self, episode_id: int) -> str:
        """Calculate dynamic difficulty based on episode progress and success rate"""
        if episode_id <= 5:
            return "easy"
        elif episode_id <= 15:
            return "medium"
        elif self.execution_summary.success_rate > 0.8:
            return "hard"
        elif self.execution_summary.success_rate < 0.5:
            return "easy"
        else:
            return "medium"

    def _select_task_type(self, episode_id: int) -> str:
        """Select task type based on episode progression"""
        task_types = [
            "app_launch", "ui_interaction", "text_input", 
            "navigation", "form_completion", "search_task",
            "media_interaction", "settings_modification"
        ]
        return task_types[episode_id % len(task_types)]

    def _calculate_adaptive_delay(self) -> float:
        """Calculate delay based on current performance"""
        if self.execution_summary.success_rate < 0.5:
            return 5.0  # Slow down if failing
        elif self.execution_summary.success_rate > 0.9:
            return 1.0  # Speed up if very successful
        else:
            return 2.0  # Default moderate pace

    def _update_execution_summary(self, result: Dict[str, Any]):
        """Update running execution summary"""
        self.execution_summary.total_episodes += 1
        if result['success']:
            self.execution_summary.successful_episodes += 1
        else:
            self.execution_summary.failed_episodes += 1
            if result.get('error'):
                self.execution_summary.errors.append(result['error'])

    async def _save_intermediate_results(self, results: List[Dict[str, Any]]):
        """Save intermediate results for monitoring"""
        output_dir = Path(self.config.output_dir)
        output_dir.mkdir(parents=True, exist_ok=True)
        
        intermediate_file = output_dir / "intermediate_results.json"
        with open(intermediate_file, 'w') as f:
            json.dump({
                'timestamp': time.time(),
                'summary': asdict(self.execution_summary),
                'results': results[-10:]  # Keep last 10 results
            }, f, indent=2)

    async def _save_final_results(self, results: List[Dict[str, Any]]):
        """Save final execution results"""
        output_dir = Path(self.config.output_dir)
        output_dir.mkdir(parents=True, exist_ok=True)
        
        # Save detailed results
        results_file = output_dir / "results.json"
        with open(results_file, 'w') as f:
            json.dump({
                'execution_summary': asdict(self.execution_summary),
                'detailed_results': results,
                'config': asdict(self.config),
                'timestamp': time.time()
            }, f, indent=2)
        
        # Save metrics summary
        metrics_file = output_dir / "metrics_summary.json"
        with open(metrics_file, 'w') as f:
            json.dump(self.metrics.get_summary(), f, indent=2)
        
        self.logger.info(f"Results saved to {output_dir}")

async def main():
    """Main entry point"""
    parser = argparse.ArgumentParser(description='QualGent Android Automation Agent')
    parser.add_argument('--config', type=str, help='Configuration file path')
    parser.add_argument('--output-dir', type=str, default='./results', help='Output directory')
    parser.add_argument('--log-level', type=str, default='INFO', help='Logging level')
    parser.add_argument('--max-episodes', type=int, default=10, help='Maximum episodes to run')
    parser.add_argument('--timeout', type=int, default=300, help='Timeout per episode (seconds)')
    
    args = parser.parse_args()
    
    # Setup observability
    setup_observability(
        service_name="qualgen-android-agent",
        environment=os.getenv("ENVIRONMENT", "development"),
        log_level=args.log_level
    )
    
    logger = get_logger(__name__)
    logger.info("Starting QualGent Android Automation Agent")
    
    try:
        # Load configuration
        config = AgentConfig.from_file(args.config) if args.config else AgentConfig.default()
        config.output_dir = args.output_dir
        config.agent_config.max_episodes = args.max_episodes
        config.agent_config.timeout = args.timeout
        
        # Create and initialize agent
        agent = QualGenAndroidAgent(config)
        
        if not await agent.initialize():
            logger.error("Agent initialization failed")
            sys.exit(1)
        
        # Run episodes
        summary = await agent.run_episodes(args.max_episodes)
        
        # Print summary
        logger.info("=" * 50)
        logger.info("EXECUTION SUMMARY")
        logger.info("=" * 50)
        logger.info(f"Total Episodes: {summary.total_episodes}")
        logger.info(f"Successful: {summary.successful_episodes}")
        logger.info(f"Failed: {summary.failed_episodes}")
        logger.info(f"Success Rate: {summary.success_rate:.1%}")
        logger.info(f"Average Duration: {summary.average_duration:.1f}s")
        logger.info(f"Total Duration: {summary.total_duration:.1f}s")
        
        if summary.errors:
            logger.warning(f"Errors encountered: {len(summary.errors)}")
            for error in summary.errors[:5]:  # Show first 5 errors
                logger.warning(f"  - {error}")
        
        # Exit with appropriate code
        sys.exit(0 if summary.success_rate > 0.5 else 1)
        
    except KeyboardInterrupt:
        logger.info("Execution interrupted by user")
        sys.exit(130)
    except Exception as e:
        logger.error(f"Unexpected error: {e}", exc_info=True)
        sys.exit(1)

if __name__ == "__main__":
    asyncio.run(main()) 